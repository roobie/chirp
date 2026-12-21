#!/usr/bin/env chirp
# Run: chirp dev-proc.test.janet   (exits non-zero on failure)
(import lexbor)
(import md4c)
(import spork/json)
(import spork/sh)
(import ./dev-proc :as dp)
(import ./directives :as dirs)

# The person's own global git config names their real directives channel. No test reads it: a run
# that needs a global config gives it its own.
(os/setenv "GIT_CONFIG_GLOBAL" "/dev/null")
(os/setenv "GIT_CONFIG_NOSYSTEM" "1")
(os/setenv "DEV_PROC_DIRECTIVES" nil)
(each [k v] [["NAME" "Test"] ["EMAIL" "test@example.com"]]
  (os/setenv (string "GIT_AUTHOR_" k) v)
  (os/setenv (string "GIT_COMMITTER_" k) v))

(def cli
  (let [file (dyn :current-file)
        abs (if (string/has-prefix? "/" file) file (string (os/cwd) "/" file))]
    (string (string/slice abs 0 (last (string/find-all "/" abs))) "/dev-proc.janet")))

(var failures 0)
(def tests @[])

(defn test [name thunk]
  (array/push tests [name thunk]))

(defn check [ok &opt msg] (unless ok (error (or msg "assertion failed"))))
(defn matches [pattern text] (check (peg/match pattern text) (string "no match for " (string/format "%q" text))))

(def DEADLINE 60)

# Runs the CLI in `cwd`; returns {:status :stdout :stderr}.
(defn run-with [opts cwd & args]
  (def env (opts :env))
  (def p (os/spawn [(dyn :executable) cli ;args] (if env :pe :p)
                   (merge (or env {}) {:cd cwd :out :pipe :err :pipe} (if (opts :in) {:in :pipe} {}))))
  (when (opts :in)
    (ev/write (p :in) (opts :in))
    (:close (p :in)))
  # A run that hangs (a fifo opened for reading, say) fails the test instead of the whole suite.
  (def deadline (or (opts :deadline) DEADLINE))
  (def [o e] (try (ev/with-deadline deadline (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
               ([_] (os/proc-kill p) (error (string "no answer within " deadline "s: " (string/join args " "))))))
  {:status (os/proc-wait p) :stdout (string (or o "")) :stderr (string (or e ""))})

(defn run [cwd & args] (run-with {} cwd ;args))

(defn tmp-dir []
  (def hex (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))
  (def dir (string (or (os/getenv "TMPDIR") "/tmp") "/dev-proc-test-" hex))
  (os/mkdir dir)
  dir)

# Records whose sections are all filled, as check requires of a durable record.
(def FILLED-BODIES
  {"decision" "## Context\nc\n\n## Decision\nd\n\n## Why\nw\n\n## Consequences\nq\n"
   "learning" "## Observation\no\n\n## Why it matters\nm\n"
   "backlog" "## Why\nw\n\n## Notes\nn\n"})

# A throwaway git repo with an initialised .work/ and two durable records.

(defn scratch-repo []
  (def dir (tmp-dir))
  (def git (os/spawn ["git" "-C" dir "init" "-q"] :p))
  (check (= 0 (os/proc-wait git)) "git init failed")
  (check (= 0 ((run dir "init") :status)))
  (defn rec [kind & args]
    (def r (run-with {:in (FILLED-BODIES kind)} dir "record" kind ;args "--body" "-"))
    (check (= 0 (r :status)) (r :stderr)))
  (rec "decision" "Shaders come from Slang" "--read-if" "changing a shader" "--read-if" "adding a render pipeline")
  (rec "learning" "Bench threads are noisy" "--read-if" "running the bench [threads]")
  dir)

(defn with-repo [f]
  (def dir (scratch-repo))
  (defer (sh/rm dir) (f dir)))

(test "--help and -h print usage"
  (fn []
    (def dir (tmp-dir))
    (defer (sh/rm dir)
      (each flag ["--help" "-h"]
        (def r (run dir flag))
        (check (= 0 (r :status)))
        (check (string/find "find <words…>" (r :stdout)))))))

(test "find --help and find -h print the find usage"
  (fn []
    (with-repo
      (fn [dir]
        (each flag ["--help" "-h"]
          (def r (run dir "find" flag))
          (check (= 0 (r :status)))
          (check (string/has-prefix? "usage: find <words…>" (r :stdout))))))))

(test "a flag the command does not accept is a usage error naming it and the valid ones"
  (fn []
    (with-repo
      (fn [dir]
        (each [args valid] [[["status" "--bogus" "x"] "--json, --detail, --help, --directives, --root"]
                            [["record" "learning" "Zqxv" "--section" "Why=y"] "--read-if"]
                            [["status" "--bogus=x"] "--json"]
                            [["note" "--bogus"] "it takes --help, --directives, --root"]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string/format "%q" r))
          (check (string/find "unknown flag --" (r :stderr)) (r :stderr))
          (check (string/find valid (r :stderr)) (r :stderr)))
        (def r (run dir "status" "--bogus" "x"))
        (check (string/find "unknown flag --bogus for status" (r :stderr)) (r :stderr))
        # nothing was created by the rejected record
        (check (not (string/find "Zqxv" ((run dir "status" "--json" "--detail") :stdout))))
        # global options and end-of-options still work
        (check (= 0 ((run dir "status" "--root" (string dir "/.work")) :status)))
        (check (= 0 ((run dir "record" "learning" "--read-if" "x" "--" "--bogus") :status)))))))

(test "find lists matching records with their cues, as text and JSON"
  (fn []
    (with-repo
      (fn [dir]
        (def text (run dir "find" "changing" "a" "shader"))
        (check (= 0 (text :status)))
        (matches ~(* "D-" (16 (+ (range "AZ") (range "27"))) "  [local] Shaders come from Slang\n    read if: changing a shader\n" -1)
                 (text :stdout))
        (def hits (json/decode (string ((run dir "find" "changing a shader" "--json") :stdout))))
        (check (= 1 (length hits)))
        (check (deep= (get-in hits [0 "cues"]) @["changing a shader"]))
        (check (= "decision" (get-in hits [0 "kind"])))
        (check (string/find "no decisions or learnings match \"xyzzy\"" ((run dir "find" "xyzzy") :stdout)))
        (check (= 2 ((run dir "find") :status)))))))

(test "a read_if with brackets is recorded, then passes check and is found"
  (fn []
    (with-repo
      (fn [dir]
        (def c (run dir "check"))
        (check (= 0 (c :status)) (string (c :stdout) (c :stderr)))
        (check (string/find "read if: running the bench [threads]" ((run dir "find" "bench") :stdout)))))))

(test "status prints the find hint on the counts line, not in JSON"
  (fn []
    (with-repo
      (fn [dir]
        (check (string/has-suffix? "learnings: 1 (find \"<topic>\" lists the ones to read)\n" ((run dir "status") :stdout)))
        (check (not (string/find "find \"<topic>\"" ((run dir "status" "--json") :stdout))))))))

(test "values that need YAML quoting are written quoted and read back"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run-with {:in (FILLED-BODIES "learning")} dir "record" "learning" "Colon cue" "--read-if" "x: y" "--read-if" "`tick` # hash" "--read-if" "true" "--body" "-"))
        (check (= 0 (r :status)) (r :stderr))
        (def c (run dir "check"))
        (check (= 0 (c :status)) (string (c :stdout) (c :stderr)))
        (def hits (json/decode (string ((run dir "find" "colon" "--json") :stdout))))
        (check (deep= (get-in hits [0 "readIf"]) @["x: y" "`tick` # hash" "true"]) (string/format "%q" hits))))))

(test "check reports a front matter value that is not a string or list"
  (fn []
    (with-repo
      (fn [dir]
        (def file (string dir "/.work/decisions/" (first (filter |(string/has-prefix? "D-" $) (os/dir (string dir "/.work/decisions"))))))
        (spit file (string/replace "read_if:" "read_if:\n  - text: more\nbad: 3\nold:" (string (slurp file))))
        (def c (run dir "check"))
        (check (not= 0 (c :status)))
        (check (string/find "key \"read_if\"" (string (c :stdout) (c :stderr))) (string (c :stdout) (c :stderr)))))))

(test "dates follow the local calendar day, not UTC"
  (fn []
    (with-repo
      (fn [dir]
        # POSIX zones 26 hours apart can never share a calendar day, whereas UTC would.
        (defn created-in [tz]
          (def r (run-with {:env {"TZ" tz}} dir "record" "backlog" (string "in " tz)))
          (check (= 0 (r :status)) (r :stderr))
          (def file (string dir "/" (last (string/split " " (string/trim (r :stdout))))))
          (last (string/split ": " (first (filter |(string/has-prefix? "created:" $) (string/split "\n" (string (slurp file))))))))
        (check (not= (created-in "UTC-14") (created-in "UTC+12")))))))

(test "new and record print just the id with --id and one JSON object with --json"
  (fn []
    (with-repo
      (fn [dir]
        (def u (run dir "new" "task" "alpha" "--id"))
        (check (= 0 (u :status)) (u :stderr))
        (matches ~(* "U-" (16 (+ (range "AZ") (range "27"))) "\n" -1) (u :stdout))
        (def uj (json/decode (string ((run dir "new" "task" "beta" "--json") :stdout))))
        (check (and (= "task/beta" (uj "label")) (= "task" (uj "type")) (= "beta" (uj "name"))))
        (check (string/has-suffix? (string "-beta") (uj "path")))
        (check (os/stat (string dir "/" (uj "path") "/STATE.md")))
        (def r (run dir "record" "learning" "Json learning" "--json"))
        (def rj (json/decode (string (r :stdout))))
        (check (and (= "learning" (rj "kind")) (string/has-suffix? ".md" (rj "path"))))
        (check (os/stat (string dir "/" (rj "path"))))
        (matches ~(* "L-" (16 (+ (range "AZ") (range "27"))) "\n" -1) ((run dir "record" "learning" "Id only" "--id") :stdout))
        # default output is unchanged
        (matches ~(* "created U-" (16 (+ (range "AZ") (range "27"))) " task/gamma: ") ((run dir "new" "task" "gamma") :stdout))))))

(defn unit-file [dir lbl]
  (def [type name] (string/split "/" lbl))
  (def j (json/decode (string ((run dir "status" lbl "--json") :stdout))))
  (string dir "/.work/" type "/" (j "id") "-" name "/STATE.md"))

(defn read-unit [dir lbl] (string (slurp (unit-file dir lbl))))

(test "new fills criteria and purpose, and --execute passes the gate in the same call"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run dir "new" "slice" "fast" "--owner" "BR,claude" "--criterion" "first holds" "--criterion" "second: holds"
                    "--purpose" "Because speed." "--execute"))
        (check (= 0 (r :status)) (r :stderr))
        (check (string/find "initialize → execute" (r :stdout)))
        (def j (json/decode (string ((run dir "status" "slice/fast" "--json") :stdout))))
        (check (= "execute" (j "mode")))
        (check (deep= (j "success_criteria") @["first holds" "second: holds"]))
        (def text (read-unit dir "slice/fast"))
        (check (string/find "## Purpose\nBecause speed.\n\n## Scope" text) text)
        (check (not (string/find "TODO: why this unit exists" text)))
        (def c (run dir "check"))
        (check (= 0 (c :status)) (string (c :stdout) (c :stderr)))))))

(test "new --execute without owner or criteria fails cleanly but keeps the unit"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run dir "new" "task" "bare" "--execute"))
        (check (not= 0 (r :status)))
        (check (string/find "gate → execute closed" (r :stderr)))
        (check (string/find "owner is empty" (r :stderr)))
        (check (string/find "success_criteria is empty" (r :stderr)))
        (check (string/find "created U-" (r :stdout)))
        (def j (json/decode (string ((run dir "status" "task/bare" "--json") :stdout))))
        (check (= "initialize" (j "mode")))))))

(test "new and record take a body split by ## headings, from a file or stdin"
  (fn []
    (with-repo
      (fn [dir]
        (def body "## Context\nBecause of **x**.\n\n## Why\nOnly reason.\n")
        (spit (string dir "/body.md") body)
        (def r (run dir "record" "decision" "From file" "--read-if" "cue" "--body-file" "body.md" "--json"))
        (check (= 0 (r :status)) (r :stderr))
        (def text (string (slurp (string dir "/" ((json/decode (string (r :stdout))) "path")))))
        (check (string/find "## Context\nBecause of **x**.\n\n## Decision\nTODO" text) text)
        (check (string/find "## Why\nOnly reason.\n\n## Consequences\nTODO" text) text)
        (def s (run-with {:in "## Purpose\nFrom stdin.\n\n## Scope\nIn: this\n```\n## not a heading\n```\n"}
                        dir "new" "task" "piped" "--body" "-"))
        (check (= 0 (s :status)) (s :stderr))
        (def st (read-unit dir "task/piped"))
        (check (string/find "## Purpose\nFrom stdin.\n\n## Scope\nIn: this\n```\n## not a heading\n```\n\n## Context" st) st)))))

(test "an unknown or repeated heading in a body is an error that leaves nothing behind"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run-with {:in "## Nonsense\nx\n"} dir "record" "learning" "Bad" "--body" "-"))
        (check (not= 0 (r :status)))
        (check (string/find "valid: Observation, Why it matters" (r :stderr)) (r :stderr))
        (check (= 1 (length (os/dir (string dir "/.work/learnings")))))
        (def p (run-with {:in "## Purpose\nx\n"} dir "new" "task" "dup" "--purpose" "y" "--body" "-"))
        (check (not= 0 (p :status)))
        (check (not (os/stat (string dir "/.work/task"))))
        (def t (run-with {:in "text first\n## Purpose\nx\n"} dir "new" "task" "dup" "--body" "-"))
        (check (string/find "must start with" (t :stderr)))))))

(test "a body keeps the lints of durable records"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run-with {:in "## Observation\nsee:\n```\ncode\n```\n"} dir "record" "learning" "Has code" "--read-if" "x" "--body" "-"))
        (check (= 0 (r :status)) (r :stderr))
        (check (string/find "code block in a durable doc" ((run dir "check") :stdout)))))))

(test "new --from promotes Done-when in order and appends explicit criteria"
  (fn []
    (with-repo
      (fn [dir]
        (each [name body extra expected]
              [["with" "## Done-when\n- one\n\n<!-- guidance -->\n- two: yes" ["--criterion" "three"] @["one" "two: yes" "three"]]
               ["alone" "## Done-when\nworks" [] @["works"]]
               ["empty" "## Why\nBecause." ["--criterion" "explicit"] @["explicit"]]]
          (def rec (run-with {:in body} dir "record" "backlog" "Later" "--id" "--body" "-"))
          (check (= 0 (rec :status)) (rec :stderr))
          (def b (string/trim (rec :stdout)))
          (def r (run dir "new" "task" name "--from" b "--owner" "BR" "--execute" ;extra))
          (check (= 0 (r :status)) (r :stderr))
          (def j (json/decode (string ((run dir "status" (string "task/" name) "--json") :stdout))))
          (check (deep= (j "success_criteria") expected) (string/format "%q" j)))))))

(test "new --from keeps the origin when the body replaces the context section"
  (fn []
    (with-repo
      (fn [dir]
        (def b (string/trim ((run dir "record" "backlog" "Later" "--id") :stdout)))
        (def r (run-with {:in "## Context & constraints\nMine.\n"} dir "new" "task" "from-b" "--from" b "--body" "-"))
        (check (= 0 (r :status)) (r :stderr))
        (def st (read-unit dir "task/from-b"))
        (check (string/find "Mine.\n\n### Origin\nPromoted from backlog: " st) st)
        (check (string/find " Later\n\n### Why" st) st)
        (check (not (string/find "<!-- origin -->" st)))))))

(defn git-in [dir & args]
  (def p (os/spawn ["git" "-C" dir ;args] :p {:out :pipe :err :pipe}))
  (def [out err] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  (check (= 0 (os/proc-wait p)) (string "git " (string/join args " ") " failed: " out err)))

# What close, drop and record --supersedes ask of a root with history before they delete.
(defn commit-all [dir &opt msg]
  (git-in dir "add" "-A")
  # dev-proc may have committed it already, in a root it saves.
  (git-in dir "commit" "-q" "--allow-empty" "-m" (or msg "save")))

(defn new-id [dir & args]
  (def r (run dir "new" ;args "--id" "--owner" "BR" "--criterion" "done"))
  (check (= 0 (r :status)) (r :stderr))
  (string/trim (r :stdout)))

(test "trailers lists the staged units, most specific first"
  (fn []
    (with-repo
      (fn [dir]
        (def slice (new-id dir "slice" "outer" "--execute"))
        (def task (new-id dir "task" "inner" "--parent" slice "--execute"))
        (git-in dir "add" ".work")
        (def r (run dir "trailers"))
        (check (= 0 (r :status)) (r :stderr))
        (check (= (string "Work: " task "\nWork: " slice "\n") (r :stdout)) (r :stdout))
        (check (string/find "last paragraph" (r :stderr)) (r :stderr))
        # the output satisfies the commit-msg check
        (spit (string dir "/msg") (string "x\n\n" (r :stdout)))
        (check (= "" ((run dir "check-msg" "msg") :stdout)))))))

# The trailers git's own parser reads from a commit message.
(defn parsed-trailers [dir msg]
  (def file (string dir "/parse-msg"))
  (spit file msg)
  (def p (os/spawn ["git" "-C" dir "interpret-trailers" "--parse" file] :p {:out :pipe}))
  (def [out] (ev/gather (ev/read (p :out) :all)))
  (os/proc-wait p)
  (string out))

(test "check-msg warns when Work: trailers sit apart from the final trailer block"
  (fn []
    (with-repo
      (fn [dir]
        (def task (new-id dir "task" "inner" "--execute"))
        (git-in dir "add" ".work")
        (def work (string "Work: " task "\n"))
        (def co "Co-Authored-By: A <a@example.com>\n")
        (defn check-msg [msg env]
          (spit (string dir "/msg") msg)
          (run-with {:env (merge {"PATH" (os/getenv "PATH")} env)} dir "check-msg" "msg"))
        # one block: git's parser sees the Work: line and check-msg is quiet
        (def one (string "x\n\n" work co))
        (check (string/find task (parsed-trailers dir one)))
        (check (= "" ((check-msg one {}) :stdout)))
        # two paragraphs: git misses the Work: line, check-msg warns but does not block
        (def two (string "x\n\n" work "\n" co))
        (check (not (string/find task (parsed-trailers dir two))))
        (def w (check-msg two {}))
        (check (= 0 (w :status)))
        (check (string/has-prefix? "warn " (w :stdout)) (w :stdout))
        (check (string/find "not read by git's trailer parser" (w :stdout)) (w :stdout))
        (check (= 1 ((check-msg two {"DEV_PROC_STRICT" "1"}) :status)))
        (check (= 1 ((check-msg two {"DEV_PROC_STRICT" "1"}) :status)))))))

# The oracle is what git stores: each case is a real `git commit` with the strict commit-msg hook
# installed, an editor script that appends text to the message file, and %(trailers) read back.
# A commit may go through exactly when git stores the unit's Work: trailer.
(test "check-msg agrees with the trailers git stores, for the messages git's own options make"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "user.name" "t")
        (git-in dir "config" "user.email" "t@example.invalid")
        (def task (new-id dir "task" "inner" "--execute"))
        (def work (string "Work: " task "\n"))
        (def co "Co-Authored-By: A <a@example.com>\n")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "start\n\n" work))
        (spit (string dir "/.git/hooks/commit-msg")
              (string "#!/bin/sh\nexec \"" (dyn :executable) "\" \"" cli "\" check-msg \"$1\"\n"))
        (os/chmod (string dir "/.git/hooks/commit-msg") "rwxr-xr-x")
        (spit (string dir "/editor.sh") "#!/bin/sh\nprintf '%s' \"$APPEND\" >> \"$1\"\n")
        (os/chmod (string dir "/editor.sh") "rwxr-xr-x")
        (var n 0)
        (var last-output "") # what the last commit printed, for a failure to show
        # Returns [committed? stored], stored being the Work: values git keeps for the commit.
        (defn commit [msg append config & flags]
          (++ n)
          (each [k v] config (git-in dir "config" k v))
          (spit (string dir "/f") (string "Work: U-AAAAAAAAAAAAAAAA\n" n "\n"))
          (git-in dir "add" "f")
          (def env {"PATH" (os/getenv "PATH") "DEV_PROC_STRICT" "1" "APPEND" append
                    "GIT_EDITOR" (string dir "/editor.sh") "HOME" dir})
          (def p (os/spawn ["git" "-C" dir "commit" "-q" "-e" "-m" msg ;flags] :pe
                           (merge env {:out :pipe :err :pipe})))
          (def [so se] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
          (def ok (= 0 (os/proc-wait p)))
          (set last-output (string so se))
          (each [k] config (git-in dir "config" "--unset" k))
          (git-in dir "reset" "-q")
          (def out (if ok
                     (let [l (os/spawn ["git" "-C" dir "log" "-1" "--format=%(trailers:key=Work,valueonly,separator=%x2C)"]
                                       :p {:out :pipe})
                           [o] (ev/gather (ev/read (l :out) :all))]
                       (os/proc-wait l)
                       (string/trim (string o)))
                     ""))
          [ok out])
        (defn stored [what msg append config & flags]
          (def [ok out] (commit msg append config ;flags))
          (check (and ok (= out task)) (string what ": expected the commit to go through storing " task ", got " ok " " (string/format "%q" out))))
        (defn refused [what msg append config & flags]
          (def [ok] (commit msg append config ;flags))
          (check (not ok) (string what ": git stores no Work: trailer, so the hook must refuse")))
        (def block (string "x\n\n" work co))
        (stored "one block" block "" {})
        (stored "a --- line in the body" (string "x\n\nsome text\n---\nmore text\n\n" work co) "" {})
        (stored "a comment inside the block" (string "x\n\n" work "# a comment\n" co) "" {})
        (stored "core.commentChar ;" (string "x\n\n" work "; a comment\n" co) "" [["core.commentChar" ";"]])
        (stored "auto, with a # line in the message" (string "# heading\n\n" work co) "" [["core.commentChar" "auto"]])
        (stored "commit -v" block "" {} "-v")
        (stored "--cleanup=scissors" (string "# kept\n\n" work co) "" {} "--cleanup=scissors")
        (stored "a Work: below the scissors line" block (string "Work: U-BBBBBBBBBBBBBBBB\n") {} "-v")
        (refused "no blank line after the subject" (string "x\n" work) "" {})
        (refused "a paragraph after the Work: one" (string "x\n\n" work "\nCloses y\n") "" {})
        (refused "prose in the last block" (string "x\n\nsome prose\nmore prose\nand more\nand again\n" work co) "" {})
        # git drops a Work: below the scissors line, and so does the check: it finds no trailer at all
        (let [[ok] (commit "x\n" work {} "-v")]
          (check (and (not ok) (string/find "no \"Work: U-…\" trailer" last-output)) last-output))))))

(test "trailers notes --trailer when code is staged without a unit file, and does not demand STATE.md"
  (fn []
    (with-repo
      (fn [dir]
        (def slice (new-id dir "slice" "outer" "--execute"))
        (spit (string dir "/code.txt") "x\n")
        (git-in dir "add" "code.txt")
        (def r (run dir "trailers"))
        (check (= 0 (r :status)))
        (check (= "" (r :stdout)))
        (check (string/find "--trailer \"Work: U-…\"" (r :stderr)) (r :stderr))
        (check (not (string/find "STATE.md" (r :stderr))) (r :stderr))
        # code-only commits pass pre-commit even in strict mode (no state-gaps check)
        (def h (run-with {:env {"DEV_PROC_STRICT" "1" "PATH" (os/getenv "PATH")}} dir "check" "--staged" "--hook"))
        (check (= 0 (h :status)) (string (h :stdout) (h :stderr)))
        (git-in dir "add" ".work")
        (def t (run dir "trailers"))
        (check (= (string "Work: " slice "\n") (t :stdout)) (t :stdout))
        (check (not (string/find "no unit file is staged" (t :stderr))) (t :stderr))))))

(defn note-test [f]
  (with-repo
    (fn [dir]
      (new-id dir "task" "noted")
      (f dir (unit-file dir "task/noted")))))

(test "note replaces Next and appends to Evidence and Harvest, with no Log section"
  (fn []
    (note-test
      (fn [dir file]
        (defn note [& args] (def r (run dir "note" "task/noted" ;args)) (check (= 0 (r :status)) (r :stderr)))
        (note "next" "- one\n- two")
        (note "evidence" "tests pass")
        (note "evidence" "and again")
        (note "harvest" "backlog: later")
        (def text (string (slurp file)))
        (check (string/find "## Next\n- one\n- two\n\n## Evidence\n" text) text)
        (check (not (string/find "## Now" text)) text)
        (check (not (string/find "## Log" text)) text)
        (check (string/find "-->\n- tests pass\n- and again\n\n## Harvest" text) text)
        (check (string/find "-->\n- [ ] backlog: later\n" text) text)
        (def c (run dir "check"))
        (check (= 0 (c :status)) (string (c :stdout) (c :stderr)))
        # an open Harvest item blocks close, as it would by hand
        (check (string/find "1 unchecked" ((run dir "close" "task/noted") :stderr)))))))

(test "note preserves text beginning with -- after the terminator"
  (fn []
    (note-test
      (fn [dir file]
        (def r (run dir "note" "task/noted" "evidence" "--" "--force was needed"))
        (check (= 0 (r :status)) (r :stderr))
        (check (string/find "--force was needed" (slurp file)) (slurp file))))))

(test "note rejects an unknown section and empty text"
  (fn []
    (note-test
      (fn [dir _]
        (check (string/find "usage: note" ((run dir "note" "task/noted" "purpose" "x") :stderr)))
        (check (string/find "needs text" ((run dir "note" "task/noted" "next") :stderr)))
        (check (string/find "no active unit" ((run dir "note" "task/none" "next" "x") :stderr)))))))

(test "note now and note log are usage errors pointing to Next and git history"
  (fn []
    (note-test
      (fn [dir file]
        (def before (string (slurp file)))
        (def rn (run dir "note" "task/noted" "now" "x"))
        (check (= 2 (rn :status)) (rn :stderr))
        (check (string/find "folded into Next" (rn :stderr)) (rn :stderr))
        (def rl (run dir "note" "task/noted" "log" "x"))
        (check (= 2 (rl :status)) (rl :stderr))
        (check (string/find "git history is the log" (rl :stderr)) (rl :stderr))
        (check (= before (string (slurp file))))))))

(test "note next is refused on a unit with open children, which are its present"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "parent" "--execute"))
        (new-id dir "task" "kid" "--parent" parent "--execute")
        (def file (unit-file dir "slice/parent"))
        (def before (string (slurp file)))
        (def r (run dir "note" "slice/parent" "next" "- later"))
        (check (= 1 (r :status)) (r :stderr))
        (check (string/find "Scope or PLAN.md" (r :stderr)) (r :stderr))
        (check (= before (string (slurp file))))
        (check (= 0 ((run dir "note" "slice/parent" "evidence" "waiting on the kid") :status)))))))

(test "a held parent keeps a Next; check warns about it once the hold is lifted"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "parent" "--execute"))
        (new-id dir "task" "kid" "--parent" parent "--execute")
        (def file (unit-file dir "slice/parent"))
        (def held (string/replace "owner:" "awaiting: owner\nowner:" (string (slurp file))))
        (spit file held)
        (def r (run dir "note" "slice/parent" "next" "waiting on the owner: which API?"))
        (check (= 0 (r :status)) (r :stderr))
        (check (not (string/find "slice/parent" ((run dir "check") :stdout))) "check is quiet while held")
        (spit file (string/replace "awaiting: owner\n" "" (string (slurp file))))
        (def c (run dir "check"))
        (check (string/find "open children and is not held" (c :stdout)) (c :stdout))
        (check (not= 0 ((run dir "note" "slice/parent" "next" "x") :status)))))))

(test "check warns on a Now section, and on a Next with content in a unit with open children"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "parent" "--execute"))
        (new-id dir "task" "kid" "--parent" parent "--execute")
        (def clean (run dir "check"))
        (check (= 0 (clean :status)) (string (clean :stdout) (clean :stderr)))
        (check (not (string/find "slice/parent" (clean :stdout))) (clean :stdout))
        (def file (unit-file dir "slice/parent"))
        (def text (string (slurp file)))
        (spit file (string/replace "## Next\n" "## Now\nbusy\n\n## Next\n- later\n" text))
        (def r (run dir "check"))
        (check (= 0 (r :status)) "a warning does not fail check")
        (check (string/find "slice/parent" (r :stdout)) (r :stdout))
        (check (string/find "\"## Now\" section" (r :stdout)) (r :stdout))
        (check (string/find "open children and is not held, but has a non-empty \"## Next\"" (r :stdout)) (r :stdout))
        (check (not (string/find "kid" (r :stdout))) "the leaf kid is not warned about")))))

(defn ok [r] (check (= 0 (r :status)) (string (r :stdout) (r :stderr))) r)

(def STRICT-ENV {:env {"DEV_PROC_STRICT" "1" "PATH" (os/getenv "PATH")}})

(defn record-body [dir kind title body & flags]
  (ok (run-with {:in body} dir "record" kind title ;flags "--body" "-")))

(defn check-out [dir] ((run dir "check") :stdout))

(test "check errors on template text left in a durable record and names the sections to write"
  (fn []
    (with-repo
      (fn [dir]
        (record-body dir "decision" "Half done" "## Context\nTODO: the forces and constraints that made a decision necessary.\n\n## Decision\nd\n\n## Why\nw\n\n## Consequences\nTODO: what this makes easier, harder, or forbidden from now on.\n" "--read-if" "x")
        (def c (run dir "check"))
        (check (not= 0 (c :status)))
        (check (string/find "error " (c :stdout)))
        (check (string/find ": unfilled template text in ## Context, ## Consequences — write these sections" (c :stdout)) (c :stdout))
        # the commit hook treats it as it treats other errors: it blocks only under DEV_PROC_STRICT
        (check (= 0 ((run dir "check" "--staged" "--hook") :status)))
        (check (not= 0 ((run-with STRICT-ENV dir "check" "--staged" "--hook") :status)))))))

(test "check errors on the template a record kind leaves untouched, learnings included"
  (fn []
    (with-repo
      (fn [dir]
        (ok (run dir "record" "learning" "Untouched" "--read-if" "x"))
        (check (string/find "unfilled template text in ## Observation, ## Why it matters" (check-out dir)) (check-out dir))))))

(test "check matches the template's own lines, so prose that starts with TODO is not flagged"
  (fn []
    (with-repo
      (fn [dir]
        (record-body dir "learning" "Prose" "## Observation\nTODO-list handling is why it broke.\n\n## Why it matters\nTODO items pile up.\n" "--read-if" "TODO-list handling")
        (check (string/find "ok (" (check-out dir)) (check-out dir))))))

(test "check flags a template line whatever its indentation or line ending"
  (fn []
    (def todo "TODO: what was discovered, as a cue (where to look via `refs`), not a description of the code.")
    (each body [(string "## Observation\n  \t" todo "\n\n## Why it matters\nm\n")
                (string "## Observation\r\n" todo "\r\n\r\n## Why it matters\r\nm\r\n")]
      (with-repo
        (fn [dir]
          (record-body dir "learning" "Edited" body "--read-if" "x")
          (check (string/find "unfilled template text in ## Observation —" (check-out dir)) (check-out dir)))))))

(test "check reports the unwritten read_if placeholder once, and not the word TODO in a real cue"
  (fn []
    (with-repo
      (fn [dir]
        (ok (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "No cue" "--body" "-"))
        (def out (check-out dir))
        (check (string/find "read_if still holds the template placeholder" out) out)
        (check (not (string/find "read_if is empty" out)) out)
        (check (not (string/find "unfilled template text" out)) out)))))

(test "check leaves template text in a unit or backlog item alone"
  (fn []
    (with-repo
      (fn [dir]
        (ok (run dir "record" "backlog" "Later"))
        (new-id dir "task" "draft")
        (def out (check-out dir))
        (check (not (string/find "TODO" out)) out)
        (check (string/find "ok (" out) out)
        (ok (run dir "status"))))))

(test "dev-proc.root outside the repo is used, covered by find and check, and kept out of commits"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (def root (string mine "/my-work"))
          (git-in dir "config" "dev-proc.root" root)
          (check (string/find (string "dev-proc.root is " root) ((run dir "status") :stderr)))
          (check (string/find root ((ok (run dir "init")) :stdout)))
          (check (os/stat (string root "/.gitkeep")))
          (check (not (os/stat (string dir "/.work/task"))))
          (def task (new-id dir "task" "private" "--execute"))
          (check (os/stat (string root "/task/" task "-private/STATE.md")))
          (def s (ok (run dir "status")))
          (check (string/has-prefix? (string "root: " root "  (out-of-band)\n") (s :stdout)) (s :stdout))
          (check (string/find task (s :stdout)))
          # refs resolve against the repo, and find sees the team's records and mine
          (spit (string dir "/code.txt") "defn thing\n")
          (ok (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "Private shader call" "--read-if" "changing a shader privately" "--ref" "code.txt#thing" "--body" "-"))
          (ok (run dir "check"))
          (def hits (json/decode (string ((run dir "find" "changing a shader" "--json") :stdout))))
          (check (= 2 (length hits)) (string/format "%q" hits))
          (check (find |(= root ($ "root")) hits))
          # code staged in the repo neither asks for nor names the private unit
          (git-in dir "add" "code.txt")
          (def t (ok (run dir "trailers")))
          (check (= "" (t :stdout) (t :stderr)) (string (t :stdout) (t :stderr)))
          (def h (ok (run-with {:env {"DEV_PROC_STRICT" "1" "PATH" (os/getenv "PATH")}} dir "check" "--staged" "--hook")))
          (check (not (string/find "STATE.md" (h :stdout))) (h :stdout))
          (check (not (string/find root (h :stdout))) (h :stdout))
          (spit (string dir "/msg") "x\n")
          (check (= "" ((run dir "check-msg" "msg") :stdout)))
          # --root still reaches the team's tree
          (check (string/has-prefix? "root: .work\n" ((ok (run dir "status" "--root" ".work")) :stdout)))
          # closing names no trailer to put in a team commit
          (ok (run dir "phase" task "finalize"))
          (def c (ok (run dir "close" task)))
          (check (not (string/find "Work:" (c :stdout))) (c :stdout))
          (check (not (os/stat (string root "/task/" task "-private")))))))))

(test "dev-proc.root inside the repo takes any name, and check warns unless it is ignored"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (ok (run dir "init"))
        (new-id dir "task" "private" "--execute")
        (check (string/has-prefix? "root: .mine  (out-of-band)\n" ((ok (run dir "status")) :stdout)))
        (check (string/find ".mine: out-of-band root is inside the repo but not git-ignored" ((run dir "check") :stdout)))
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (check (not (string/find "out-of-band" ((ok (run dir "check")) :stdout))))
        # from a subdirectory too
        (os/mkdir (string dir "/sub"))
        (check (string/has-prefix? "root: .mine  (out-of-band)\n" ((ok (run (string dir "/sub") "status")) :stdout)))))))

# Closes a unit and supersedes a decision in the configured root; returns [task-id old-decision-id].
(defn close-and-supersede [dir]
  (def task (new-id dir "task" "private" "--execute"))
  (ok (run dir "phase" task "finalize"))
  (def old (string/trim ((ok (run dir "record" "decision" "Old call" "--read-if" "x" "--id")) :stdout)))
  [task old])

(test "a root without git history keeps closed units and superseded records in closed/"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (def root (string mine "/w"))
          (git-in dir "config" "dev-proc.root" root)
          (ok (run dir "init"))
          (def [task old] (close-and-supersede dir))
          (def c (ok (run dir "close" task)))
          (check (string/find (string "moved " task) (c :stdout)) (c :stdout))
          (check (not (string/find "Work:" (c :stdout))) (c :stdout))
          (check (os/stat (string root "/closed/task/" task "-private/STATE.md")))
          (def r (ok (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "New call" "--read-if" "x" "--supersedes" old "--body" "-")))
          (check (not (string/find "Supersedes:" (r :stdout))) (r :stdout))
          (check (= 1 (length (filter |(string/has-prefix? old $) (os/dir (string root "/closed/decisions"))))))
          (check (empty? (filter |(string/has-prefix? old $) (os/dir (string root "/decisions")))))
          # closed/ is out of view, but dig reads it
          (def s (ok (run dir "status")))
          (check (not (string/find task (s :stdout))) (s :stdout))
          (ok (run dir "check"))
          (check (empty? (json/decode (string ((ok (run dir "find" "Old" "--json")) :stdout)))))
          (def d (ok (run dir "dig" task)))
          (check (string/find "# task/private" (d :stdout)) (d :stdout))
          (check (string/find "# D-" ((ok (run dir "dig" old)) :stdout)))
          (check (string/find "no closed copy" ((run dir "dig" "U-AAAAAAAAAAAAAAAA") :stderr))))))))

(test "a git-ignored root in the repo has no history; one in a repo of its own does"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (ok (run dir "init"))
        (def [task _] (close-and-supersede dir))
        (ok (run dir "close" task))
        (check (os/stat (string dir "/.mine/closed/task/" task "-private")))))
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (git-in mine "init" "-q")
          (git-in dir "config" "dev-proc.root" mine)
          (ok (run dir "init"))
          (def [task old] (close-and-supersede dir))
          (commit-all mine)
          (def c (ok (run dir "close" task)))
          (check (string/find "deleted" (c :stdout)) (c :stdout))
          (check (not (os/stat (string mine "/closed"))))
          (def r (ok (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "New call" "--read-if" "x" "--supersedes" old "--body" "-")))
          (check (not (string/find "Supersedes:" (r :stdout))) (r :stdout))
          (check (not (os/stat (string mine "/closed")))))))))

# ---------- a repo git refuses, and what a removal may delete

(defn new-backlog [dir title]
  (def id (string/trim ((ok (run dir "record" "backlog" title "--id")) :stdout)))
  (def name (find |(string/has-prefix? id $) (os/dir (string dir "/.work/backlog"))))
  [id (string dir "/.work/backlog/" name)])

(defn record-decision [dir title & flags]
  (def r (ok (run dir "record" "decision" title "--read-if" "x" ;flags "--id")))
  (string/trim (r :stdout)))

# A unit in finalize, a decision and a backlog item, all committed; returns [task old backlog].
(defn committed-removables [dir]
  (def task (new-id dir "task" "guarded" "--execute"))
  (ok (run dir "phase" task "finalize"))
  (def old (record-decision dir "Old call"))
  (def [backlog _] (new-backlog dir "Stale"))
  (commit-all dir)
  [task old backlog])

(def PLAIN-ENV
  {:env {"PATH" (os/getenv "PATH") "HOME" (os/getenv "HOME") "GIT_CONFIG_GLOBAL" "/dev/null" "GIT_CONFIG_NOSYSTEM" "1"}})

# git reads this as "the repo belongs to someone else", as it does for a second user.
(def REFUSING-ENV
  {:env (merge (PLAIN-ENV :env) {"GIT_TEST_ASSUME_DIFFERENT_OWNER" "1"})})

(defn no-closed? [dir] (not (os/stat (string dir "/.work/closed"))))

# What each command that needs history says, and leaves, when git refuses the repo. `fix` is the path
# the safe.directory line names, nil where ownership is not the trouble. The repo is committed first
# so that only the refusal can stop a command.
(defn check-refused [dir env fix &opt break-repo]
  (def [task old backlog] (committed-removables dir))
  (when break-repo (break-repo dir))
  (def before (os/dir (string dir "/.work/decisions")))
  (each args [["close" task] ["drop" backlog] ["record" "decision" "New" "--read-if" "x" "--supersedes" old]
              ["dig" task] ["dig" "O-AAAAAAAAAAAAAAAA"] ["apply" "O-AAAAAAAAAAAAAAAA"]]
    (def r (run-with env dir ;args))
    (check (not= 0 (r :status)) (string/join args " "))
    (check (string/find "git refuses the repo at " (r :stderr)) (string (string/join args " ") ": " (r :stderr)))
    (if fix
      (check (string/find (string "\n  to trust it, run: git config --global --add safe.directory " fix) (r :stderr)) (r :stderr))
      (check (not (string/find "safe.directory" (r :stderr))) (r :stderr))))
  (check (no-closed? dir) "nothing was archived")
  (check (os/stat (string dir "/.work/task/" task "-guarded/STATE.md")) "the unit is kept")
  (check (os/stat (string dir "/.work/backlog")))
  (check (deep= before (os/dir (string dir "/.work/decisions"))) "no record was written")
  # Even a plain write could belong in the private root git cannot tell us about.
  (each args [["note" task "next" "still here"] ["record" "learning" "Plain" "--read-if" "x"]
              ["new" "task" "plain"] ["init"]]
    (def r (run-with env dir ;args))
    (check (not= 0 (r :status)))
    (check (string/find "--root" (r :stderr)) (r :stderr)))
  (ok (run-with env dir "note" task "next" "still here" "--root" ".work"))
  # status and check answer, and list the refusal as a problem of the root.
  (def s (ok (run-with env dir "status")))
  (check (string/find "  ⚠ history unavailable: git refuses the repo at " (s :stdout)) (s :stdout))
  (def j (json/decode (string ((ok (run-with env dir "status" "--json")) :stdout))))
  (check (string/find "history unavailable" (string/join (j "problems") "\n")) (string/format "%q" (j "problems")))
  (def c (run-with env dir "check"))
  (check (string/find "history unavailable: git refuses the repo at " (c :stdout)) (c :stdout)))

(test "a repo git refuses on ownership fails the commands that need history, naming the safe.directory line"
  (fn []
    (with-repo
      (fn [dir] (check-refused dir REFUSING-ENV (os/realpath dir))))))

(test "a .git that is broken another way is refused too, with git's reason and no safe.directory line"
  (fn []
    (each break-repo [(fn [dir] (spit (string dir "/.git/HEAD") "garbage\n"))
                      (fn [dir]
                        (os/rename (string dir "/.git") (string dir "/.git-moved"))
                        (spit (string dir "/.git") "gitdir: /nonexistent/dev-proc-test\n"))]
      (with-repo
        (fn [dir] (check-refused dir PLAIN-ENV nil break-repo))))))

(test "the safe.directory line quotes a repo path that holds a space"
  (fn []
    (def parent (tmp-dir))
    (defer (sh/rm parent)
      (def dir (string parent "/a b"))
      (os/mkdir dir)
      (git-in dir "init" "-q")
      (ok (run dir "init"))
      (check-refused dir REFUSING-ENV (string "'" (os/realpath dir) "'")))))

(defn removal-refused [r what named]
  (check (not= 0 (r :status)) (r :stdout))
  (check (string/find (string "cannot remove " what ": its history does not hold these as they are on disk:") (r :stderr)) (r :stderr))
  (check (string/find named (r :stderr)) (r :stderr)))

(test "close refuses what its history does not hold as it is on disk, in a team root, and changes nothing"
  (fn []
    (each [what spoil named]
          [["an untracked file" (fn [d] (spit (string d "/notes.md") "mine\n")) "notes.md (not in HEAD)"]
           ["a modified file" (fn [d] (spit (string d "/STATE.md") (string (slurp (string d "/STATE.md")) "\nmore\n"))) "STATE.md (changed since HEAD)"]
           ["a staged-only file" (fn [d] (spit (string d "/new.md") "x\n") (git-in d "add" "new.md")) "new.md (not in HEAD)"]
           ["an ignored file" (fn [d] (spit (string d "/scratch.tmp") "x\n")) "scratch.tmp (not in HEAD, ignored)"]]
      (with-repo
        (fn [dir]
          (spit (string dir "/.gitignore") "*.tmp\n")
          (def [task _ _] (committed-removables dir))
          (def unit (string dir "/.work/task/" task "-guarded"))
          (spoil unit)
          (def r (run dir "close" task))
          (removal-refused r (string task " task/guarded") named)
          (check (os/stat (string unit "/STATE.md")) what)
          (check (no-closed? dir) what))))))

(test "a removal goes ahead once everything under it is committed, and a file already gone is no loss"
  (fn []
    (with-repo
      (fn [dir]
        (def [task old backlog] (committed-removables dir))
        (def unit (string dir "/.work/task/" task "-guarded"))
        (spit (string unit "/notes.md") "mine\n")
        (check (not= 0 ((run dir "close" task) :status)))
        (commit-all dir)
        (os/rm (string unit "/notes.md"))
        (ok (run dir "close" task))
        (check (not (os/stat unit)))))))

(test "drop and record --supersedes refuse uncommitted files, and the refusal writes no record"
  (fn []
    (with-repo
      (fn [dir]
        (def [_ old backlog] (committed-removables dir))
        (def decisions (string dir "/.work/decisions"))
        (def old-file (string decisions "/" (find |(string/has-prefix? old $) (os/dir decisions))))
        (spit old-file (string (slurp old-file) "\nedited\n"))
        (def before (os/dir decisions))
        (def r (run dir "record" "decision" "New" "--read-if" "x" "--supersedes" old))
        (removal-refused r old "(changed since HEAD)")
        (check (deep= before (os/dir decisions)))
        (def [fresh fresh-file] (new-backlog dir "Fresh"))
        (removal-refused (run dir "drop" fresh) fresh "(not in HEAD)")
        (check (os/stat fresh-file))
        # new --from moves the text into the unit, so it needs no commit
        (ok (run dir "new" "task" "promoted" "--from" fresh))))))

(test "the guard holds in an out-of-band root of its own repo, and a root with no history needs none"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (git-in mine "init" "-q")
          (git-in dir "config" "dev-proc.root" (string mine "/w"))
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (def r (run dir "close" task))
          (removal-refused r (string task " task/private") "(not in HEAD)")
          (check (not (os/stat (string mine "/w/closed")))))))))

(test "dig also reads closed/ where the root has history"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (git-in dir "config" "dev-proc.root" (string mine "/w"))
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (ok (run dir "close" task))
          (check (os/stat (string mine "/w/closed/task/" task "-private/STATE.md")))
          # the root gets a history later; what it kept before stays in closed/
          (git-in mine "init" "-q")
          (commit-all mine)
          (def d (ok (run dir "dig" task)))
          (check (string/find "# task/private" (d :stdout)) (d :stdout))
          (check (string/find "closed; kept in" (d :stdout)) (d :stdout))
          (check (string/find "no history found for U-AAAAAAAAAAAAAAAA" ((run dir "dig" "U-AAAAAAAAAAAAAAAA") :stderr))))))))

(test "outside a git repo the unit and record commands work against the nearest work dir"
  (fn []
    (def dir (tmp-dir))
    (defer (sh/rm dir)
      (check (string/find "found from here up to /" ((run dir "status") :stderr)))
      (ok (run dir "init"))
      (check (os/stat (string dir "/.work/.gitkeep")))
      (os/mkdir (string dir "/sub"))
      (def sub (string dir "/sub"))
      (def task (new-id sub "task" "loose" "--execute"))
      (check (os/stat (string dir "/.work/task/" task "-loose/STATE.md")))
      (ok (run sub "note" task "next" "working"))
      (ok (run sub "rescope" task "--name" "looser"))
      (def s (ok (run sub "status")))
      (check (string/has-prefix? "root: .work\n" (s :stdout)) (s :stdout))
      (check (string/find "task/looser" (s :stdout)) (s :stdout))
      # refs resolve against the work dir's parent
      (spit (string dir "/code.txt") "defn thing\n")
      (def old (string/trim ((ok (run-with {:in (FILLED-BODIES "decision")} sub "record" "decision" "Loose call" "--read-if" "loose work" "--ref" "code.txt#thing" "--id" "--body" "-")) :stdout)))
      (ok (run sub "check"))
      (check (string/find old ((ok (run sub "find" "loose work")) :stdout)))
      (ok (run sub "record" "decision" "Looser call" "--read-if" "x" "--supersedes" old))
      (check (string/find old ((ok (run sub "dig" old)) :stdout)))
      # no history, so close keeps the unit and names no trailer
      (ok (run sub "phase" task "finalize"))
      (def c (ok (run sub "close" task)))
      (check (not (string/find "Work:" (c :stdout))) (c :stdout))
      (check (os/stat (string dir "/.work/closed/task/" task "-looser/STATE.md")))
      (check (string/find "# task/looser" ((ok (run sub "dig" task)) :stdout)))
      # --root reaches a work dir elsewhere
      (def other (tmp-dir))
      (defer (sh/rm other)
        (ok (run other "init"))
        (new-id other "task" "elsewhere")
        (check (string/find "task/elsewhere" ((ok (run sub "status" "--root" (string other "/.work"))) :stdout)))))))

(test "outside a git repo the git-only commands say they need git"
  (fn []
    (def dir (tmp-dir))
    (defer (sh/rm dir)
      (ok (run dir "init"))
      (spit (string dir "/msg") "x\n")
      (each args [["trailers"] ["check-msg" "msg"] ["hooks" "install"] ["report"] ["check" "--staged"]]
        (def r (run dir ;args))
        (check (not= 0 (r :status)) (string/join args " "))
        (check (string/find "needs a git repository" (r :stderr)) (r :stderr)))
      (check (not (os/stat (string dir "/.git")))))))

(test "outside a git repo a global dev-proc.root is not used"
  (fn []
    (def dir (tmp-dir))
    (def home (tmp-dir))
    (defer (do (sh/rm dir) (sh/rm home))
      (spit (string home "/.gitconfig") (string "[dev-proc]\n\troot = " home "/mine\n"))
      (def env {"HOME" home "PATH" (os/getenv "PATH")})
      (ok (run-with {:env env} dir "init"))
      (check (os/stat (string dir "/.work")))
      (check (not (os/stat (string home "/mine")))))))

(test "DEV_PROC_ROOT is the default for --root, in and out of a git repo"
  (fn []
    (def plain (tmp-dir))
    (def mine (tmp-dir))
    (defer (do (sh/rm plain) (sh/rm mine))
      (def root (string mine "/.mine"))
      (defn env [v] {:env {"DEV_PROC_ROOT" v "PATH" (os/getenv "PATH") "HOME" (os/getenv "HOME")}})
      (check (string/find "DEV_PROC_ROOT is " ((run-with (env root) plain "status") :stderr)))
      (ok (run-with (env root) plain "init"))
      (check (os/stat (string root "/.gitkeep")))
      (check (not (os/stat (string plain "/.work"))))
      (ok (run plain "init"))
      (new-id plain "task" "elsewhere")
      (def t (string/trim ((ok (run-with (env root) plain "new" "task" "pinned" "--id")) :stdout)))
      (check (os/stat (string root "/task/" t "-pinned/STATE.md")))
      (check (string/find "task/pinned" ((ok (run-with (env root) plain "status")) :stdout)))
      # --root on the command line wins
      (def s (ok (run-with (env root) plain "status" "--root" (string plain "/.work"))))
      (check (string/find "task/elsewhere" (s :stdout)) (s :stdout))
      (check (not (string/find "task/pinned" (s :stdout))) (s :stdout))
      # in a git repo it comes before the nearest .work/
      (with-repo
        (fn [dir]
          (def r (ok (run-with (env root) dir "status")))
          (check (string/find "task/pinned" (r :stdout)) (r :stdout))))
      # a relative value is refused: it would mean something else in each subdirectory
      (def r (run-with (env ".mine") mine "status"))
      (check (not= 0 (r :status)))
      (check (string/find "not an absolute path" (r :stderr)) (r :stderr)))))

(test "dev-proc.root expands ~"
  (fn []
    (with-repo
      (fn [dir]
        (def home (tmp-dir))
        (defer (sh/rm home)
          (def env {"HOME" home "PATH" (os/getenv "PATH")})
          (git-in dir "config" "dev-proc.root" "~/notes/work")
          (ok (run-with {:env env} dir "init"))
          (check (os/stat (string home "/notes/work/.gitkeep"))))))))

(test ".dev-proc.toml work_dir renames the work dir of its own directory only"
  (fn []
    (with-repo
      (fn [dir]
        (spit (string dir "/.dev-proc.toml") "work_dir = \".tasks\"\n")
        (check (string/find "created .tasks/" ((ok (run dir "init")) :stdout)))
        (def task (new-id dir "task" "renamed" "--execute"))
        (check (os/stat (string dir "/.tasks/task/" task "-renamed/STATE.md")))
        (check (string/has-prefix? "root: .tasks\n" ((ok (run dir "status")) :stdout)))
        # the old .work beside it is no longer read, and check says so
        (def c (ok (run dir "check")))
        (check (string/find ".work: not read, since .dev-proc.toml names .tasks" (c :stdout)) (c :stdout))
        (check (string/find "no decisions or learnings match" ((run dir "find" "changing a shader") :stdout)))
        # the hooks and trailers follow the renamed dir
        (git-in dir "add" ".tasks" ".dev-proc.toml")
        (check (= (string "Work: " task "\n") ((ok (run dir "trailers")) :stdout)))
        # a subdirectory keeps .work unless it has a file of its own
        (os/mkdir (string dir "/sub"))
        (ok (run (string dir "/sub") "init" "."))
        (check (os/stat (string dir "/sub/.work/.gitkeep")))
        (spit (string dir "/sub/.dev-proc.toml") "# sub's own\nwork_dir = \"_w\"\n")
        (ok (run (string dir "/sub") "init"))
        (check (string/has-prefix? "root: sub/_w\n" ((ok (run (string dir "/sub") "status")) :stdout)))
        (check (string/find "sub/.work: not read" ((run dir "check") :stdout)))))))

(test "a bad .dev-proc.toml is an error naming it, and an empty one means .work"
  (fn []
    (with-repo
      (fn [dir]
        (def file (string dir "/.dev-proc.toml"))
        (each [text want] [["work_dir = \"a/b\"\n" "work_dir must be one directory name"]
                           ["work_dir = \"..\"\n" "work_dir must be one directory name"]
                           ["work_dir = 3\n" "work_dir must be one directory name"]
                           ["workdir = \".x\"\n" "unknown key \"workdir\""]
                           ["work_dir = \n" "input is not valid TOML"]]
          (spit file text)
          # a command on one root stops; the sweep reports it and goes on
          (def r (run dir "status"))
          (check (not= 0 (r :status)) text)
          (check (string/find (string ".dev-proc.toml: " want) (r :stderr)) (r :stderr))
          (def c (run dir "check"))
          (check (not= 0 (c :status)) text)
          (check (string/find (string ".dev-proc.toml: " want) (c :stdout)) (c :stdout)))
        (spit file "")
        (check (string/has-prefix? "root: .work\n" ((ok (run dir "status")) :stdout)))))))

(test "a git-ignored .dev-proc.toml is skipped with a warning"
  (fn []
    (with-repo
      (fn [dir]
        (spit (string dir "/.dev-proc.toml") "work_dir = \".tasks\"\n")
        (spit (string dir "/.git/info/exclude") ".dev-proc.toml\n")
        (def s (ok (run dir "status")))
        (check (string/has-prefix? "root: .work\n" (s :stdout)) (s :stdout))
        (check (string/find ".dev-proc.toml is git-ignored, so it is skipped" (s :stderr)) (s :stderr))))))

(test "dig finds a record deleted before the work dir was renamed"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "user.name" "t")
        (git-in dir "config" "user.email" "t@example.invalid")
        (def b (string/trim ((ok (run dir "record" "backlog" "Gone soon" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-qm" "add")
        (git-in dir "rm" "-q" (string ".work/backlog/" (first (os/dir (string dir "/.work/backlog")))))
        (git-in dir "commit" "-qm" "drop")
        (git-in dir "mv" ".work" ".tasks")
        (spit (string dir "/.dev-proc.toml") "work_dir = \".tasks\"\n")
        (git-in dir "add" ".dev-proc.toml")
        (git-in dir "commit" "-qm" "rename")
        (def r (ok (run dir "dig" b)))
        (check (string/find (string "===== .work/backlog/" b "-gone-soon.md") (r :stdout)) (r :stdout))))))

(test "report sums up the units and records of a range, the last tag..HEAD by default"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "user.name" "t")
        (git-in dir "config" "user.email" "t@example.invalid")
        (defn commit [msg & ids]
          (git-in dir "add" "-A")
          (git-in dir "commit" "-qm" (string msg "\n\n" (string/join (map |(string "Work: " $) ids) "\n"))))
        (commit "base")
        (git-in dir "tag" "v1")
        (def s (new-id dir "slice" "outer" "--execute"))
        (def t (new-id dir "task" "done" "--parent" s "--execute"))
        (def x (new-id dir "task" "dropped" "--parent" s "--execute"))
        (def y (new-id dir "task" "moved" "--parent" s))
        # What is closed has to be committed, in the phase it is closed from.
        (ok (run dir "phase" t "finalize"))
        (ok (run dir "phase" x "finalize"))
        (commit "start" t x y s)
        (ok (run dir "close" t))
        (commit "finish t" t)
        (def d (string/trim ((ok (run dir "record" "decision" "Why x stopped" "--read-if" "x" "--id")) :stdout)))
        (ok (run dir "close" x "--scrap" "--decision" d))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "scrap x\n\nWork: " x "\nDecision: " d))
        (ok (run dir "rescope" y "--name" "renamed"))
        (commit "rescope y" y)
        (def r (ok (run dir "report")))
        (def lines (string/split "\n" (r :stdout)))
        (check (string/has-prefix? "v1..HEAD: 4 commits, " (lines 0)) (r :stdout))
        (check (= (string/slice (r :stdout) (length (lines 0)))
                  (string "\ndelivered\n  " t " task/done  2 commits  in slice/outer\n"
                          "scrapped\n  " x " task/dropped  2 commits  in slice/outer\n"
                          "open\n  " y " task/renamed  2 commits  new  in slice/outer\n"
                          "  " s " slice/outer  1 commit  new\n"
                          "records  decisions +1  learnings +0  backlog +0\n"))
               (r :stdout))
        # a revision means <rev>..HEAD; JSON carries the same
        (def j (json/decode (string ((ok (run dir "report" "HEAD~1" "--json")) :stdout))))
        (check (= "HEAD~1..HEAD" (j "range")))
        (check (= 1 (j "commits")))
        (check (deep= (j "units") @[@{"id" y "label" "task/renamed" "outcome" "open" "started" false "commits" 1
                                      "parent" s "parentLabel" "slice/outer" "problem" :null}])
               (string/format "%q" (j "units")))
        # without a tag it is all of HEAD's history, which holds the scratch records
        (git-in dir "tag" "-d" "v1")
        (check (string/find "decisions +2  learnings +1" ((ok (run dir "report")) :stdout)))
        (check (string/find "is it a range" ((run dir "report" "nope..HEAD") :stderr)))))))

(test "report and dig read no more of git's output than a document or a command may"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "user.name" "t")
        (git-in dir "config" "user.email" "t@example.invalid")
        (def s (new-id dir "slice" "outer" "--execute"))
        (def t (new-id dir "task" "huge" "--parent" s "--execute"))
        (def state (string dir "/.work/task/" t "-huge/STATE.md"))
        (spit state (string (slurp state) "\n" (string/repeat "x" (* 2 1024 1024)) "\n"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "start\n\nWork: " t))
        (git-in dir "rm" "-q" (string ".work/task/" t "-huge/STATE.md"))
        (git-in dir "commit" "-qm" (string "finish\n\nWork: " t))
        # a committed STATE.md over a document's size is not read: the unit stays, without its parent
        (def r (ok (run dir "report" "HEAD~1")))
        (check (string/find (string t " task/huge  1 commit") (r :stdout)) (r :stdout))
        (check (not (string/find "in slice/outer" (r :stdout))) (r :stdout))
        (check (string/find "  parent unknown: larger than 1 MiB\n" (r :stdout)) (r :stdout))
        (def j (json/decode (string ((ok (run dir "report" "HEAD~1" "--json")) :stdout))))
        (check (= "larger than 1 MiB" (get-in j ["units" 0 "problem"])) (string/format "%q" j))
        # dig does not print it either
        (def d (ok (run dir "dig" t)))
        (check (string/find "(not shown: larger than 1 MiB)" (d :stdout)) (d :stdout))
        (check (< (length (d :stdout)) 4096))
        # a log past what one command may read is refused, not cut short
        (def msg (string dir "/huge-msg"))
        (spit msg (string "big\n\n" (string/repeat (string (string/repeat "y" 1023) "\n") (* 65 1024)) "\nWork: " t "\n"))
        (git-in dir "commit" "-q" "--allow-empty" "-F" msg)
        (def big (run dir "report" "HEAD~1"))
        (check (not= 0 (big :status)))
        (check (string/find "is past the 64 MiB one command may read" (big :stderr)) (big :stderr))
        (def big-log (run dir "log" t))
        (check (not= 0 (big-log :status)))
        (check (string/find "is past the 64 MiB one command may read" (big-log :stderr)) (big-log :stderr))
        # --since-state stays advisory on budget overflow: exit 0 with incomplete-history outcome
        (def big-audit (ok (run dir "log" t "--since-state")))
        (check (string/find (string "incomplete history for " t) (big-audit :stdout)) (big-audit :stdout))
        (check (string/find "budget" (big-audit :stdout)) (big-audit :stdout))
        (def big-audit-j (json/decode ((ok (run dir "log" t "--since-state" "--json")) :stdout)))
        (check (= "incomplete-history" (big-audit-j "status")) (string/format "%q" big-audit-j))
        (check (= :null (big-audit-j "state_commit")) (string/format "%q" big-audit-j))
        (check (= 0 (big-audit-j "total")) (string/format "%q" big-audit-j))
        (check (deep= @[] (big-audit-j "commits")) (string/format "%q" big-audit-j))))))

# Adds a front matter line to a work file.
(defn add-front [file line]
  (spit file (string/replace "---\n" (string "---\n" line "\n") (string (slurp file)))))

(defn status-json [dir & args]
  (def r (run dir "status" ;args "--json"))
  (check (= 0 (r :status)) (r :stderr))
  (json/decode (r :stdout)))

(def date-peg (peg/compile ~(* (4 :d) "-" (2 :d) "-" (2 :d) -1)))
(defn date? [v] (and (string? v) (peg/match date-peg v)))

# {heading text} of the decoded sections, in their order, as [heading text] pairs.
(defn pairs-of [sections] (map |[($ "heading") ($ "text")] sections))
(defn text-of [sections heading] (get (find |(= ($ "heading") heading) sections) "text"))

(defn record-file [dir kind id]
  (def sub (string dir "/.work/" kind))
  (string sub "/" (find |(string/has-prefix? id $) (os/dir sub))))

# ---------- decision importance

(test "record --importance writes a decision's importance, and refuses local, other words and other kinds"
  (fn []
    (with-repo
      (fn [dir]
        (each level ["cornerstone" "structural"]
          (def id (record-decision dir (string "A " level " call") "--importance" level))
          (check (string/find (string "\nimportance: " level "\n") (slurp (record-file dir "decisions" id)))))
        (def local (record-decision dir "A local call"))
        (check (not (string/find "\nimportance:" (slurp (record-file dir "decisions" local)))))
        (def before (os/dir (string dir "/.work/decisions")))
        (each [args says] [[["decision" "Local" "--importance" "local"] "a local decision leaves it off"]
                           [["decision" "None" "--importance" "none"] "cornerstone or structural"]
                           [["decision" "Big" "--importance" "Cornerstone"] "cornerstone or structural"]
                           [["learning" "Learnt" "--importance" "structural"] "for decisions only, not a learning"]
                           [["backlog" "Later" "--importance" "structural"] "for decisions only, not a backlog"]]
          (def r (run dir "record" ;args "--read-if" "x"))
          (check (= 2 (r :status)) (string/format "%q" [args r]))
          (check (string/find says (r :stderr)) (r :stderr)))
        (check (deep= before (os/dir (string dir "/.work/decisions"))))
        (check (not (string/find "Learnt" ((run dir "status" "--json") :stdout))))))))

(test "importance sets, raises and clears a decision's importance, and refuses what is not a level or a decision"
  (fn []
    (with-repo
      (fn [dir]
        (def id (record-decision dir "Ranked call"))
        (def file (record-file dir "decisions" id))
        (def [backlog _] (new-backlog dir "Not a decision"))
        (ok (run dir "importance" id "structural"))
        # placed after status, where record --importance writes it
        (check (string/find "status: accepted\nimportance: structural\n" (slurp file)) (slurp file))
        (ok (run dir "importance" id "none"))
        (check (not (string/find "\nimportance:" (slurp file))) (slurp file))
        # raising to cornerstone needs no flag: the rule that it is the owner's call is SKILL.md's
        (ok (run dir "importance" id "cornerstone"))
        (check (string/find "\nimportance: cornerstone\n" (slurp file)))
        (ok (run dir "importance" id "cornerstone"))
        (each args [[id "local"] [id "Structural"] [id] [backlog "structural"] ["task/x" "structural"]]
          (def r (run dir "importance" ;args))
          (check (= 2 (r :status)) (string/format "%q" [args r])))
        (check (= 4 ((run dir "importance" "D-AAAAAAAAAAAAAAAA" "structural") :status)))
        (check (string/find "\nimportance: cornerstone\n" (slurp file)))))))

(test "lowering or clearing a cornerstone, and superseding one, need --force, and the refusal names it"
  (fn []
    (with-repo
      (fn [dir]
        (def id (record-decision dir "The project rests here" "--importance" "cornerstone"))
        (def file (record-file dir "decisions" id))
        (commit-all dir)
        (def before (string (slurp file)))
        (each args [["importance" id "structural"] ["importance" id "none"]
                    ["record" "decision" "Replacement" "--read-if" "x" "--supersedes" id]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string/format "%q" [args r]))
          (check (string/find (string id " \"The project rests here\" is a cornerstone") (r :stderr)) (r :stderr))
          (check (string/find "--force" (r :stderr)))
          (check (string/find "not proof of their consent" (r :stderr)))
          (check (= before (string (slurp file))) (string/format "%q" args)))
        (check (= 2 (length (os/dir (string dir "/.work/decisions")))) "the refused record wrote nothing")
        (ok (run dir "importance" id "structural" "--force"))
        (check (string/find "\nimportance: structural\n" (slurp file)))
        # a structural decision is lowered and superseded without the flag
        (ok (run dir "importance" id "none"))
        (ok (run dir "importance" id "cornerstone"))
        (commit-all dir)
        (def r (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "Replacement" "--read-if" "x"
                         "--supersedes" id "--force" "--body" "-" "--id"))
        (check (= 0 (r :status)) (r :stderr))
        (check (not (os/stat file)))
        # the replacement does not inherit the rank: it is local unless --importance says otherwise
        (check (not (string/find "\nimportance:" (slurp (record-file dir "decisions" (string/trim (r :stdout)))))))))))

(test "a supersede of several decisions is refused, writing nothing, when any one of them is a cornerstone"
  (fn []
    (with-repo
      (fn [dir]
        (def plain (record-decision dir "A plain call"))
        (def core (record-decision dir "A cornerstone call" "--importance" "cornerstone"))
        (commit-all dir)
        (def decisions (string dir "/.work/decisions"))
        (def before (os/dir decisions))
        (def r (run dir "record" "decision" "Both replaced" "--read-if" "x" "--supersedes" (string plain "," core)))
        (check (= 2 (r :status)) (string/format "%q" r))
        (check (string/find (string core " \"A cornerstone call\" is a cornerstone") (r :stderr)) (r :stderr))
        (check (not (string/find plain (r :stderr))) (r :stderr))
        (check (deep= (sorted before) (sorted (os/dir decisions))))))))

(test "record refuses --force without --supersedes, writing nothing"
  (fn []
    (with-repo
      (fn [dir]
        (def decisions (string dir "/.work/decisions"))
        (def before (os/dir decisions))
        (each kind ["decision" "learning"]
          (def r (run dir "record" kind "Forced" "--read-if" "x" "--force"))
          (check (= 2 (r :status)) (string/format "%q" [kind r]))
          (check (string/find "--force is for --supersedes" (r :stderr)) (r :stderr)))
        (check (deep= (sorted before) (sorted (os/dir decisions))))
        (check (not (string/find "Forced" ((run dir "status" "--json") :stdout))))))))

(test "check refuses an importance outside the set or off a decision, and a decision status outside accepted|proposed"
  (fn []
    (with-repo
      (fn [dir]
        (def id (record-decision dir "Checked call"))
        (def file (record-file dir "decisions" id))
        (def [backlog bfile] (new-backlog dir "Ranked item"))
        (def learning (first (filter |(string/has-prefix? "L-" $) (os/dir (string dir "/.work/learnings")))))
        (def lfile (string dir "/.work/learnings/" learning))
        (ok (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "Fine call" "--read-if" "x"
                      "--importance" "structural" "--body" "-"))
        (defn errors [] (filter |(string/has-prefix? "error " $) (string/split "\n" ((run dir "check") :stdout))))
        (defn has [what] (check (find |(string/find what $) (errors)) (string/format "%q" (errors))))
        (def base (length (errors)))
        (def text (string (slurp file)))
        (spit file (string/replace "status: accepted" "status: superseded\nimportance: local" text))
        (has "status \"superseded\" is not one of accepted, proposed")
        (has "importance \"local\" is not one of cornerstone, structural")
        (spit file (string/replace "status: accepted\n" "importance:\n  - cornerstone\n" text))
        (has "status is missing")
        (has "importance \"cornerstone\" is not one of")
        (spit file (string/replace "status: accepted\n" "status: accepted\nimportance:\n  - cornerstone\n" text))
        (has "importance \"cornerstone\" is not one of cornerstone, structural")
        (check (= (+ base 1) (length (errors))) (string/format "%q" (errors)))
        (spit file (string/replace "status: accepted" "status: proposed\nimportance: cornerstone" text))
        (check (= base (length (errors))) (string/format "%q" (errors)))
        (add-front bfile "importance: structural")
        (add-front lfile "importance: cornerstone")
        (has "importance is for decisions only, not a backlog")
        (has "importance is for decisions only, not a learning")))))

(test "find shows each hit's importance in relevance order; status lists the cornerstones and --json carries importance"
  (fn []
    (with-repo
      (fn [dir]
        (def body (FILLED-BODIES "decision"))
        (defn rec [title cue & flags]
          (string/trim ((ok (run-with {:in body} dir "record" "decision" title "--read-if" cue ;flags "--body" "-" "--id")) :stdout)))
        (def core (rec "Mork is a platform" "changing what the engine is for" "--importance" "cornerstone"))
        (def shape (rec "The engine is split by layer" "changing the engine engine layers" "--importance" "structural"))
        (def text ((ok (run dir "find" "engine" "layers")) :stdout))
        (def hits (json/decode (string ((ok (run dir "find" "engine" "layers" "--json")) :stdout))))
        (check (deep= (map |($ "id") hits) @[shape core]) (string/format "%q" hits))
        (check (deep= (map |($ "importance") hits) @["structural" "cornerstone"]))
        (check (< (string/find (string shape "  [structural] The engine is split by layer") text)
                  (string/find (string core "  [cornerstone] Mork is a platform") text)) text)
        (check (nil? (get (first (json/decode (string ((run dir "find" "shader" "--json") :stdout)))) "importance")))
        (check (string/find "  [local] Shaders come from Slang" ((run dir "find" "shader") :stdout)))
        (check (string/find "  Bench threads are noisy" ((run dir "find" "bench") :stdout)))
        (check (not (string/find "[local] Bench" ((run dir "find" "bench") :stdout))))
        # a stray importance on a learning (check's to report) is never shown as if it counted
        (def lfile (string dir "/.work/learnings/" (first (os/dir (string dir "/.work/learnings")))))
        (add-front lfile "importance: cornerstone")
        (check (string/find "  Bench threads are noisy\n" ((run dir "find" "bench") :stdout)))
        (check (not (string/find "[cornerstone]" ((run dir "find" "bench") :stdout))))
        (check (nil? (get (first (json/decode (string ((run dir "find" "bench" "--json") :stdout)))) "importance")))
        (def status ((ok (run dir "status")) :stdout))
        (check (string/has-suffix? (string "cornerstones (the owner's to change):\n  " core "  Mork is a platform\n") status) status)
        (check (not (string/find shape status)))
        (def records (tabseq [r :in ((status-json dir) "records")] (r "id") r))
        (check (= "cornerstone" (get-in records [core "importance"])))
        (check (= "structural" (get-in records [shape "importance"])))
        (check (string/find "importance: cornerstone" ((ok (run dir "status" core)) :stdout)))
        (ok (run dir "importance" core "none" "--force"))
        (check (not (string/find "cornerstones" ((ok (run dir "status")) :stdout))))))))

(test "status <unit> --json gives the sections in document order, without the template's comments"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "page" "--purpose" "Show it.") :status)))
        (check (= 0 ((run dir "note" "task/page" "next" "Working.") :status)))
        (def out ((run dir "status" "task/page" "--json") :stdout))
        (def sections ((json/decode out) "sections"))
        (check (deep= (map |($ 0) (pairs-of sections))
                      @["Purpose" "Scope" "Context & constraints" "Next" "Evidence" "Harvest"]))
        (check (= "Show it." (text-of sections "Purpose")))
        (check (= "Working." (text-of sections "Next")))
        (check (= "" (text-of sections "Harvest")))
        (check (not (string/find "<!--" out)))))))

(test "repeated headings, CRLF lines and fenced ## lines come through as separate, ordered sections"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "page") :status)))
        (def file (unit-file dir "task/page"))
        (spit file (string (string/replace-all "\n" "\r\n" (string (slurp file))) "\r\n## Harvest\r\nsecond\r\n```\r\n## not a heading\r\n```\r\n"))
        (def sections ((status-json dir "task/page") "sections"))
        (def harvests (filter |(= "Harvest" ($ "heading")) sections))
        (check (= 2 (length harvests)))
        (check (= "second\n```\n## not a heading\n```" ((last harvests) "text")) (string/format "%q" harvests))
        (check (not (string/find "\r" (string/format "%q" sections))))
        (check (= "Harvest" (get (last sections) "heading")))))))

(test "status <unit> --json gives the harvest items with kind, text and done, and tolerates others"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "page") :status)))
        (check (= 0 ((run dir "note" "task/page" "harvest" "decision: pick the ordered map") :status)))
        (check (= 0 ((run dir "note" "task/page" "harvest" "backlog: later") :status)))
        (def file (unit-file dir "task/page"))
        (spit file (string/replace "- [ ] backlog: later" "- [x] backlog: later\n  and wrapped\n- [ ] a free-form note\n- [X] process: tidy" (string (slurp file))))
        (def items ((status-json dir "task/page") "harvest"))
        (check (deep= items @[@{"kind" "decision" "text" "pick the ordered map" "done" false}
                              @{"kind" "backlog" "text" "later\nand wrapped" "done" true}
                              @{"kind" "other" "text" "a free-form note" "done" false}
                              @{"kind" "process" "text" "tidy" "done" true}])
               (string/format "%q" items))))))

(test "harvest items ignore comments, tolerate spacing, and end a continuation at an unindented line"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "page") :status)))
        (def file (unit-file dir "task/page"))
        (spit file (string (slurp file) "<!-- - [ ] backlog: hidden -->\n- [x]  learning: spaced\n  more\nplain line\n  not a continuation\n- [ ]\n"))
        (def items ((status-json dir "task/page") "harvest"))
        (check (deep= items @[@{"kind" "learning" "text" "spaced\nmore" "done" true}
                              @{"kind" "other" "text" "" "done" false}])
               (string/format "%q" items))
        # close counts the same open item, even one with no text
        (check (= 0 ((run dir "phase" "task/page" "finalize" "--force" "--reason" "testing close gate") :status)))
        (def c (run dir "close" "task/page"))
        (check (string/find "1 unchecked item(s)" (c :stderr)) (c :stderr))))))

(test "a unit's awaiting flag shows in its status and in the tree, with any value; absent when unset, and created shows"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "held") :status)))
        (check (= 0 ((run dir "new" "task" "free") :status)))
        (check (nil? ((status-json dir "task/held") "awaiting")))
        (add-front (unit-file dir "task/held") "awaiting: owner")
        (check (= "owner" ((status-json dir "task/held") "awaiting")))
        (def by-label (tabseq [u :in ((status-json dir) "units")] (u "label") u))
        (check (= "owner" (get-in by-label ["task/held" "awaiting"])))
        (check (not (has-key? (by-label "task/free") "awaiting")))
        (check (date? ((status-json dir "task/held") "created")))))))

(test "the tree's units carry their sections and harvest only with --detail"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "page" "--purpose" "Show it.") :status)))
        (def plain (get-in (status-json dir) ["units" 0]))
        (check (not (or (has-key? plain "sections") (has-key? plain "harvest"))))
        (def detailed (get-in (status-json dir "--detail") ["units" 0]))
        (check (= "Show it." (text-of (detailed "sections") "Purpose")))
        (check (date? (detailed "created")))
        (check (date? (plain "created")))
        (check (deep= (detailed "harvest") @[]))))))

(test "--detail gives every unit the success criteria and gate status <unit> --json gives"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "ready" "--criterion" "it holds" "--owner" "me") :status)))
        (check (= 0 ((run dir "new" "task" "bare") :status)))
        (def plain (get-in (status-json dir) ["units" 0]))
        (check (not (or (has-key? plain "success_criteria") (has-key? plain "gate"))))
        (each u ((status-json dir "--detail") "units")
          (def one (status-json dir (u "label")))
          (check (deep= (u "success_criteria") (one "success_criteria")))
          (check (deep= (u "gate") (one "gate"))))
        (def by-label (tabseq [u :in ((status-json dir "--detail") "units")] (u "label") u))
        (check (deep= (get-in by-label ["task/ready" "success_criteria"]) @["it holds"]))
        (check (not (empty? (get-in by-label ["task/bare" "gate"]))))))))

# The first key a JSON text repeats within one object, or nil. The encoder indents by nesting, so a
# line's keys belong to the object whose keys share its indent; a line less indented ends deeper ones.
(defn repeated-key [text]
  (def seen @{})
  (var dup nil)
  (each line (string/split "\n" text)
    (def indent (- (length line) (length (string/triml line))))
    (each depth (filter |(> $ indent) (keys seen)) (put seen depth nil))
    (when-let [m (peg/match ~(* (capture (any " ")) "\"" (capture (to "\"")) "\": ") line)]
      (def [pad key] m)
      (def keys (or (seen (length pad)) (let [fresh @{}] (put seen (length pad) fresh) fresh)))
      (when (keys key) (set dup (or dup key)))
      (put keys key true)))
  dup)

(test "no JSON object in a unit's or the detailed tree's status repeats a key"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "new" "task" "one" "--criterion" "it holds" "--owner" "me") :status)))
        (check (= 0 ((run dir "new" "task" "two") :status)))
        (each args [["task/one" "--json"] ["--json" "--detail"]]
          (def r (run dir "status" ;args))
          (check (nil? (repeated-key (r :stdout))) (string args " repeats " (repeated-key (r :stdout)))))
        (check (= "x" (repeated-key "{\n  \"x\": 1,\n  \"x\": 2\n}")))))))

(test "records in the tree carry their front matter fields and problems, and sections only with --detail"
  (fn []
    (with-repo
      (fn [dir]
        (def id (string/trim ((run dir "record" "backlog" "Wait for BR" "--id") :stdout)))
        (def file (record-file dir "backlog" id))
        (add-front file "needs: owner")
        (add-front file "priority: \"2\"")
        (def records (tabseq [r :in ((status-json dir) "records")] (r "kind") r))
        (def b (records "backlog"))
        (check (and (= "owner" (b "needs")) (= "2" (b "priority")) (date? (b "created"))) (string/format "%q" b))
        (check (deep= (b "problems") @[]))
        (check (not (has-key? b "sections")))
        (def d (records "decision"))
        (check (and (= "accepted" (d "status")) (date? (d "date"))))
        (check (not (has-key? d "needs")))
        (def detailed (tabseq [r :in ((status-json dir "--detail") "records")] (r "kind") r))
        (check (string? (text-of (get-in detailed ["backlog" "sections"]) "Why")))
        (check (string? (text-of (get-in detailed ["decision" "sections"]) "Consequences")))))))

(test "status <record-id> gives one record in full, as JSON or as its fields"
  (fn []
    (with-repo
      (fn [dir]
        (def r (run-with {:in "## Why\nBecause.\n\n## Notes\nSee <!-- hidden --> there."} dir
                         "record" "backlog" "Second" "--body" "-" "--id"))
        (check (= 0 (r :status)) (r :stderr))
        (def id (string/trim (r :stdout)))
        (def j (status-json dir id))
        (check (= id (j "id")))
        (check (= "backlog" (j "kind")))
        (check (= "Because." (text-of (j "sections") "Why")))
        (check (= "See  there." (text-of (j "sections") "Notes")))
        (check (string/find "created: 20" ((run dir "status" id) :stdout)))
        (def human ((run dir "status" id) :stdout))
        (check (= 1 (length (string/find-all id (first (string/split "\n" human))))) human)
        (check (string/find "file: .work/backlog/" human))
        (def unknown (run dir "status" "B-AAAAAAAAAAAAAAAA"))
        (check (not= 0 (unknown :status)))
        (check (string/find "no record \"B-AAAAAAAAAAAAAAAA\"" (unknown :stderr)) (unknown :stderr))))))

(test "status --json lists every backlog record, broken ones too, as many as the human form counts"
  (fn []
    (with-repo
      (fn [dir]
        (each name ["one" "two" "three"] (check (= 0 ((run dir "record" "backlog" name) :status))))
        (spit (string dir "/.work/backlog/B-AAAAAAAAAAAAAAAA-broken.md") "no front matter\n")
        (def listed (filter |(= "backlog" ($ "kind")) ((status-json dir) "records")))
        (check (= 4 (length listed)))
        (check (string/find "backlog: 4 " ((run dir "status") :stdout)))
        (check (some |(not (empty? ($ "problems"))) listed))))))

(test "front matter fields come out by type: scalars as strings, lists as arrays, empty ones left out"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "record" "backlog" "Plain") :status)))
        (def file (record-file dir "backlog" (string/trim ((run dir "record" "backlog" "Typed" "--id") :stdout))))
        (add-front file "needs:")
        (add-front file "refs: one/path#sym")
        (add-front file "supersedes:\n  - D-AAAAAAAAAAAAAAAA\n  - D-BBBBBBBBBBBBBBBB")
        (add-front file "priority: [\"1\", \"2\"]")
        (def r (find |(string/find "Typed" ($ "title")) ((status-json dir) "records")))
        (check (not (has-key? r "needs")) "an empty value is left out")
        (check (deep= (r "refs") @["one/path#sym"]) "a single string is a list of one")
        (check (deep= (r "supersedes") @["D-AAAAAAAAAAAAAAAA" "D-BBBBBBBBBBBBBBBB"]))
        (check (= "1, 2" (r "priority")) "a list in a scalar field is joined")
        (check (not (has-key? (find |(string/find "Plain" ($ "title")) ((status-json dir) "records")) "refs")))))))

# ---------- a work dir from a checkout that is not trusted

(defn symlink [target link]
  (check (= 0 (os/proc-wait (os/spawn ["ln" "-s" target link] :p))) "ln -s failed"))

(defn problems-of [dir]
  (def j (status-json dir))
  (array/concat @[] (j "problems") ;(map |($ "problems") (j "units")) ;(map |($ "problems") (j "records"))))

(defn has-problem [dir text]
  (def all (problems-of dir))
  (check (find |(string/find text $) all) (string "no problem with " text " in " (string/format "%q" all)))
  (def c (run dir "check"))
  (check (not= 0 (c :status)) "check passed")
  (check (string/find text (c :stdout)) (c :stdout)))

(test "a symlinked STATE.md or record is not read, and shows as a problem"
  (fn []
    (with-repo
      (fn [dir]
        (def outside (string (tmp-dir) "/elsewhere.md"))
        (defer (sh/rm (string/slice outside 0 (last (string/find-all "/" outside))))
          (spit outside "---\nphase: execute\n---\n\n# outside\n")
          (def id (new-id dir "task" "linked"))
          (def state (unit-file dir "task/linked"))
          (os/rm state)
          (symlink outside state)
          (def rec (record-file dir "decisions" (first (map |($ "id") ((status-json dir) "records")))))
          (os/rm rec)
          (symlink outside rec)
          (has-problem dir "not read: is a symlink")
          (def j (status-json dir))
          (def u (find |(= ($ "id") id) (j "units")))
          (check (= :null (u "phase")) "the unit's front matter was read through the link")
          (check (find |(= ($ "title") "") (j "records")) "the record's body was read through the link")
          (check (not= 0 ((run dir "phase" id "finalize" "--force" "--reason" "symlink test") :status)))
          (check (not= 0 ((run dir "note" id "evidence" "more") :status)))
          (check (= "---\nphase: execute\n---\n\n# outside\n" (string (slurp outside))) "written through the link"))))))

(test "a symlink where a unit, type, or record directory belongs is not followed"
  (fn []
    (with-repo
      (fn [dir]
        (def outside (tmp-dir))
        (defer (sh/rm outside)
          (new-id dir "task" "real")
          (os/mkdir (string outside "/U-AAAAAAAAAAAAAAAA-evil"))
          (spit (string outside "/U-AAAAAAAAAAAAAAAA-evil/STATE.md") "---\nphase: execute\n---\n\n# evil\n")
          (symlink (string outside "/U-AAAAAAAAAAAAAAAA-evil") (string dir "/.work/task/U-AAAAAAAAAAAAAAAA-evil"))
          (symlink outside (string dir "/.work/slice"))
          (sh/rm (string dir "/.work/learnings"))
          (symlink outside (string dir "/.work/learnings"))
          (has-problem dir "task/U-AAAAAAAAAAAAAAAA-evil: is a symlink, not followed")
          (has-problem dir "slice: is a symlink, not followed")
          (has-problem dir "learnings: is a symlink, not followed")
          (def j (status-json dir))
          (check (= 1 (length (j "units"))) "only the real unit loads")
          (check (not (find |(= ($ "kind") "learning") (j "records"))))
          (check (string/find "slice: is a symlink" ((run dir "status") :stdout))))))))

(test "a document over the size cap is not read, one under it is"
  (fn []
    (with-repo
      (fn [dir]
        (new-id dir "task" "big")
        (new-id dir "task" "fine")
        (def pad (fn [n] (string/repeat "x" n)))
        (def cap 1048576)
        (defn grow [lbl bytes]
          (def f (unit-file dir lbl))
          (spit f (string (slurp f) "\n" (pad (- bytes (length (slurp f)) 1)))))
        (grow "task/big" (+ cap 1))
        (grow "task/fine" cap)
        (has-problem dir "not read: larger than 1 MiB")
        (def units (get (status-json dir) "units"))
        (check (= 1 (length (filter |(not (empty? ($ "problems"))) units))) "only the big one")
        (check (find |(and (= ($ "label") "task/fine") (= ($ "phase") "initialize")) units))))))

(test "a fifo in a document's place is refused without being opened"
  (fn []
    (with-repo
      (fn [dir]
        (new-id dir "task" "piped")
        (def state (unit-file dir "task/piped"))
        (os/rm state)
        (check (= 0 (os/proc-wait (os/spawn ["mkfifo" state] :p))) "mkfifo failed")
        (has-problem dir "not read: is a fifo, not a file")))))

(defn repo-with-linked-work [f]
  (def outside (tmp-dir))
  (def repo (tmp-dir))
  (defer (do (sh/rm outside) (sh/rm repo))
    (check (= 0 ((run outside "init") :status)))
    (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))))
    (symlink (string outside "/.work") (string repo "/.work"))
    (f repo (string outside "/.work"))))

(defn refused [repo want]
  (def r (run repo "status"))
  (check (not= 0 (r :status)))
  (check (string/find want (r :stderr)) (r :stderr))
  (def c (run repo "check"))
  (check (not= 0 (c :status)))
  (check (string/find want (c :stdout)) (c :stdout)))

(test "a work dir found by searching that is a symlink out of the repo is refused"
  (fn []
    (repo-with-linked-work
      (fn [repo outside-work]
        (refused repo "work dir is a symlink")))))

(test "a refused checkout bounds discovery, and only an explicit root receives writes"
  (fn []
    (repo-with-linked-work
      (fn [repo outside-work]
        (git-in repo "config" "dev-proc.root" outside-work)
        (def sub (string repo "/sub"))
        (os/mkdir sub)
        (def s (run-with REFUSING-ENV sub "status"))
        (check (string/find "work dir is a symlink" (s :stderr)) (s :stderr))
        (def r (run-with REFUSING-ENV sub "new" "task" "private"))
        (check (not= 0 (r :status)))
        (check (not (os/stat (string outside-work "/task"))))
        (ok (run-with REFUSING-ENV sub "new" "task" "private" "--root" outside-work))
        (check (os/stat (string outside-work "/task")))))))

(test "a work dir the operator names may be outside the repo"
  (fn []
    (repo-with-linked-work
      (fn [repo outside-work]
        (ok (run repo "status" "--root" outside-work))
        (ok (run-with {:env {"DEV_PROC_ROOT" outside-work}} repo "status"))
        (git-in repo "config" "dev-proc.root" outside-work)
        (ok (run repo "status"))))))

(test "a work dir that is a symlink is refused even inside the repo, or when dangling"
  (fn []
    (with-repo
      (fn [dir]
        (os/rename (string dir "/.work") (string dir "/store"))
        (symlink "store" (string dir "/.work"))
        (refused dir "work dir is a symlink")
        (os/rm (string dir "/.work"))
        (symlink "nowhere" (string dir "/.work"))
        (refused dir "work dir is a symlink")))))

(test "a repo whose only root is refused is reported, not taken for having no work dir"
  (fn []
    (with-repo
      (fn [dir]
        (os/rename (string dir "/.work") (string dir "/store"))
        (symlink "store" (string dir "/.work"))
        (def s (run dir "status"))
        (check (= 2 (s :status)) (string "a single-root command fails with 2, got " (s :status)))
        (check (string/find "work dir is a symlink" (s :stderr)) (s :stderr))
        (def c (run dir "check"))
        (check (= 1 (c :status)) (string "check exits 1, got " (c :status) ": " (c :stderr)))
        (check (string/find "work dir is a symlink" (c :stdout)) (c :stdout))
        (def f (run dir "find" "anything"))
        (check (not= 3 (f :status)) "find does not call it no work dir")
        (check (string/find "work dir is a symlink" (f :stderr)) (f :stderr))))))

(test "a committed link to a git-ignored root or to the git dir is not a team root"
  (fn []
    (with-repo
      (fn [dir]
        (os/mkdir (string dir "/sub"))
        (spit (string dir "/.git/info/exclude") ".mine\n")
        (ok (run dir "init" "--root" (string dir "/.mine")))
        (new-id dir "task" "private" "--root" (string dir "/.mine"))
        (symlink "../.mine" (string dir "/sub/.work"))
        (def r (run (string dir "/sub") "status"))
        (check (not= 0 (r :status)))
        (check (string/find "work dir is a symlink" (r :stderr)) (r :stderr))
        (def c (run dir "check"))
        (check (string/find "sub/.work: work dir is a symlink" (c :stdout)) (c :stdout))
        (check (not (string/find "private" (c :stdout))) "a private unit showed")
        (os/rm (string dir "/sub/.work"))
        (symlink "../.git" (string dir "/sub/.work"))
        (check (not= 0 ((run (string dir "/sub") "status") :status)))
        (check (string/find "sub/.work: work dir is a symlink" ((run dir "check") :stdout)))))))

(test "a ignored plain work dir is still a work dir, and a .dev-proc.toml cannot name .git"
  (fn []
    (with-repo
      (fn [dir]
        (os/mkdir (string dir "/sub"))
        (spit (string dir "/.git/info/exclude") "sub/.work\n")
        (ok (run (string dir "/sub") "init"))
        (check (string/find "(out-of-band)" ((ok (run (string dir "/sub") "status")) :stdout)))
        (spit (string dir "/.dev-proc.toml") "work_dir = \".git\"\n")
        (check (string/find "work_dir cannot be .git" ((run dir "status") :stderr)))))))

(test "a linked .dev-proc.toml, dangling or not, is refused and a sweep goes on past it"
  (fn []
    (with-repo
      (fn [dir]
        (def other (tmp-dir))
        (defer (sh/rm other)
          (spit (string other "/c.toml") "work_dir = \".x\"\n")
          (os/mkdir (string dir "/sub"))
          (new-id dir "task" "fine")
          (each target [(string other "/c.toml") "missing.toml"]
            (symlink target (string dir "/sub/.dev-proc.toml"))
            (def r (run (string dir "/sub") "status"))
            (check (not= 0 (r :status)))
            (check (string/find ".dev-proc.toml: not read: is a symlink" (r :stderr)) (r :stderr))
            (def c (run dir "check"))
            (check (not= 0 (c :status)))
            (check (string/find "sub/.dev-proc.toml: not read: is a symlink" (c :stdout)) (c :stdout))
            (os/rm (string dir "/sub/.dev-proc.toml"))))))))

(defn big-file [path bytes] (spit path (string "---\nstatus: accepted\n---\n\n# big\n" (string/repeat "x" bytes))))

(test "a ref is looked up only in a regular, small file inside the repo"
  (fn []
    (with-repo
      (fn [dir]
        (def outside (tmp-dir))
        (defer (sh/rm outside)
          (spit (string dir "/real.rs") "fn foo() {}\n")
          (spit (string outside "/o.rs") "fn foo() {}\n")
          (symlink "real.rs" (string dir "/inside.rs"))
          (symlink (string outside "/o.rs") (string dir "/outside.rs"))
          (symlink "/dev/zero" (string dir "/zero.rs"))
          (big-file (string dir "/huge.rs") 1048576)
          (check (= 0 (os/proc-wait (os/spawn ["mkfifo" (string dir "/pipe.rs")] :p))))
          (def rec (record-file dir "decisions" (first (map |($ "id") ((status-json dir) "records")))))
          (defn set-refs [& refs]
            (spit rec (string "---\nstatus: accepted\ndate: 2026-11-10\nread_if:\n  - x\nrefs:\n"
                              (string/join (map |(string "  - " $) refs) "\n") "\n---\n\n# A decision\n")))
          (spit (string dir "/.git/info/exclude") "built.rs\n")
          (spit (string dir "/built.rs") "fn foo() {}\n")
          (set-refs "inside.rs#foo" "real.rs#foo")
          (check (= 0 ((run dir "check") :status)) "links inside the repo are fine")
          (each [ref want] [["outside.rs#foo" "lies outside the repo"]
                            ["zero.rs#foo" "lies outside the repo"]
                            ["pipe.rs#foo" "is a fifo, not a file"]
                            [".git/config#core" "is git-ignored or in the git dir"]
                            ["built.rs#foo" "is git-ignored or in the git dir"]
                            ["huge.rs#foo" "too large to check the symbol"]]
            (set-refs "real.rs#foo" ref)
            (def c (run dir "check"))
            (check (not= 0 (c :status)) ref)
            (check (string/find want (c :stdout)) (c :stdout))))))))

# ---------- refs that name their repo

# The environment without inherited GIT_* bindings (a hook exports GIT_DIR, which would send every
# fixture's git at the repo being committed), with `gitconfig` as the only global git config.
(defn clean-env [gitconfig]
  (def env @{})
  (eachp [k v] (os/environ) (unless (string/has-prefix? "GIT_" k) (put env k v)))
  (merge env {"GIT_CONFIG_GLOBAL" gitconfig "GIT_CONFIG_NOSYSTEM" "1"
              "GIT_AUTHOR_NAME" "t" "GIT_AUTHOR_EMAIL" "t@t" "GIT_COMMITTER_NAME" "t" "GIT_COMMITTER_EMAIL" "t@t"}))

(defn git-with [env dir & args]
  (def p (os/spawn ["git" "-C" dir ;args] :pe (merge env {:out :pipe :err :pipe})))
  (def [_ e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  (check (= 0 (os/proc-wait p)) (string "git " (string/join args " ") " failed: " e)))

# Two repos, alpha and beta, sharing one out-of-band root outside both, as a person's checkouts of
# two projects would; alpha also has a worktree with uncommitted work. `f` gets a table of the dirs,
# the env, and (ref-problem cwd ref): the check problem with `ref` as a record's only ref, or nil.
(defn with-two-repos [f]
  (def base (tmp-dir))
  (defer (sh/rm base)
    (def dirs {:alpha (string base "/alpha") :beta (string base "/beta") :tree (string base "/alpha-tree")
               :root (string base "/shared-work") :plain (string base "/plain")})
    (def gitconfig (string base "/gitconfig"))
    (spit gitconfig "")
    (def env (clean-env gitconfig))
    (each d [:alpha :beta :plain] (os/mkdir (dirs d)))
    (each d [:alpha :beta]
      (git-with env (dirs d) "init" "-q")
      (git-with env (dirs d) "config" "dev-proc.root" (dirs :root))
      (git-with env base "config" "--file" gitconfig (string "dev-proc-repo." d ".path") (dirs d)))
    (git-with env base "config" "--file" gitconfig "dev-proc-repo.plain.path" (dirs :plain))
    (spit (string (dirs :alpha) "/a.rs") "fn foo() {}\n")
    (git-with env (dirs :alpha) "add" "a.rs")
    (git-with env (dirs :alpha) "commit" "-q" "-m" "a")
    (git-with env (dirs :alpha) "worktree" "add" "-q" (dirs :tree))
    (spit (string (dirs :tree) "/wip.rs") "fn wip() {}\n")
    (spit (string (dirs :beta) "/b.rs") "fn bar() {}\n")
    (os/mkdir (dirs :root))
    (ok (run-with {:env env} (dirs :alpha) "init"))
    (def id (string/trim ((ok (run-with {:env env} (dirs :alpha) "record" "decision" "Shared" "--read-if" "x" "--id"))
                          :stdout)))
    (def rec (string (dirs :root) "/decisions/" (find |(string/has-prefix? id $) (os/dir (string (dirs :root) "/decisions")))))
    (defn ref-problem [cwd ref]
      (spit rec (string "---\nstatus: accepted\ndate: 2026-11-16\nread_if:\n  - x\nrefs:\n  - " ref
                        "\n---\n\n# " id " Shared\n"))
      (def out ((run-with {:env env} cwd "check") :stdout))
      (find |(string/find (string "ref " ref ":") $) (string/split "\n" out)))
    (f dirs env ref-problem)))

(test "a ref that names its repo resolves in that repo's checkout from another repo"
  (fn []
    (with-two-repos
      (fn [dirs env ref-problem]
        (check (nil? (ref-problem (dirs :alpha) "beta:b.rs#bar")) "beta's ref from alpha")
        (check (nil? (ref-problem (dirs :beta) "alpha:a.rs#foo")) "alpha's ref from beta")
        (check (string/find "\"baz\" not found" (ref-problem (dirs :alpha) "beta:b.rs#baz")))
        (check (string/find "file not found" (ref-problem (dirs :beta) "alpha:b.rs")))))))

(test "a ref naming the repo the command runs in resolves in the current worktree"
  (fn []
    (with-two-repos
      (fn [dirs env ref-problem]
        (check (nil? (ref-problem (dirs :tree) "alpha:wip.rs#wip")) "the worktree's uncommitted file")
        (check (string/find "file not found" (ref-problem (dirs :alpha) "alpha:wip.rs#wip"))
               "the main checkout has no wip.rs")
        (check (string/find "file not found" (ref-problem (dirs :beta) "alpha:wip.rs#wip"))
               "from another repo the mapped checkout is read, not its worktrees")))))

(test "a ref to a repo that is not configured, or not a checkout, is a check problem"
  (fn []
    (with-two-repos
      (fn [dirs env ref-problem]
        (check (string/find "no repo gamma is configured" (ref-problem (dirs :alpha) "gamma:x.rs#foo")))
        (check (string/find "not the top of a git checkout" (ref-problem (dirs :alpha) "plain:x.rs")))
        (def r (run-with {:env env} (dirs :alpha) "check"))
        (check (= 1 (r :status)) (r :stderr))))))

(test "a ref into a named repo keeps the untrusted-checkout guards"
  (fn []
    (with-two-repos
      (fn [dirs env ref-problem]
        (spit (string (dirs :beta) "/.git/info/exclude") "built.rs\n")
        (spit (string (dirs :beta) "/built.rs") "fn bar() {}\n")
        (symlink (string (dirs :alpha) "/a.rs") (string (dirs :beta) "/other.rs"))
        (check (string/find "is git-ignored or in the git dir" (ref-problem (dirs :alpha) "beta:built.rs#bar")))
        (check (string/find "lies outside the repo" (ref-problem (dirs :alpha) "beta:other.rs#foo")))))))

(test "a ref without a repo resolves against the repo the command runs in"
  (fn []
    (with-two-repos
      (fn [dirs env ref-problem]
        (check (nil? (ref-problem (dirs :alpha) "a.rs#foo")))
        (check (string/find "file not found" (ref-problem (dirs :beta) "a.rs#foo")))
        (check (string/find "file not found" (ref-problem (dirs :alpha) "sub/x:y.rs"))
               "a colon after a slash is part of the path")))))

(test "new, record and rescope write nothing through a linked directory"
  (fn []
    (with-repo
      (fn [dir]
        (def outside (tmp-dir))
        (defer (sh/rm outside)
          (def task (new-id dir "task" "mover"))
          (symlink outside (string dir "/.work/slice"))
          (sh/rm (string dir "/.work/backlog"))
          (symlink outside (string dir "/.work/backlog"))
          (each cmd [["new" "slice" "x" "--owner" "BR"]
                     ["record" "backlog" "Idea"]
                     ["rescope" task "--type" "slice"]]
            (def r (run dir ;cmd))
            (check (not= 0 (r :status)) (string/join cmd " "))
            (check (string/find "is a symlink" (r :stderr)) (r :stderr))
            (check (empty? (os/dir outside)) (string "written through for " (string/join cmd " "))))
          (check (os/stat (string dir "/.work/task/" (first (os/dir (string dir "/.work/task"))) "/STATE.md"))
                 "the unit was moved away"))))))

(test "a unit whose STATE.md was refused is not changed half way"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "task" "stuck"))
        (def state (unit-file dir "task/stuck"))
        (os/rm state)
        (symlink "nowhere" state)
        (each cmd [["rescope" id "--name" "moved"] ["note" id "evidence" "more"] ["phase" id "execute" "--force" "--reason" "symlink test"]]
          (def r (run dir ;cmd))
          (check (not= 0 (r :status)))
          (check (string/find "cannot be changed: not read: is a symlink" (r :stderr)) (r :stderr)))
        (check (string/find "-stuck" (first (os/dir (string dir "/.work/task")))) "the folder was renamed")))))

(test "an unreadable file or folder is a problem, not a crash or a missing STATE.md"
  (fn []
    # root can read anything, so there is nothing to refuse
    (when (= "0" (string/trim (sh/exec-slurp "id" "-u"))) (break))
    (with-repo
      (fn [dir]
        (new-id dir "task" "locked")
        (new-id dir "task" "shut")
        (def locked (os/dir (string dir "/.work/task")))
        (def [a b] (let [names (sort locked)] [(string dir "/.work/task/" (names 0)) (string dir "/.work/task/" (names 1))]))
        (defer (do (os/chmod (string a "/STATE.md") 8r644) (os/chmod b 8r755))
          (os/chmod (string a "/STATE.md") 0)
          (os/chmod b 8r644)
          (def c (run dir "check"))
          (check (string/find "not read: cannot be opened" (c :stdout)) (c :stdout))
          (check (string/find "not read: cannot be read" (c :stdout)) (c :stdout))
          (check (not (string/find "missing STATE.md" (c :stdout))) (c :stdout)))))))

(test "an oversize record is a problem on that record"
  (fn []
    (with-repo
      (fn [dir]
        (big-file (string dir "/.work/decisions/D-AAAAAAAAAAAAAAAA-big.md") 1048576)
        (def c (run dir "check"))
        (check (string/find "D-AAAAAAAAAAAAAAAA-big.md: not read: larger than 1 MiB" (c :stdout)) (c :stdout))))))

(test "the documents one command reads may use only so many bytes between them"
  (fn []
    (with-repo
      (fn [dir]
        (for i 0 66
          (big-file (string dir "/.work/decisions/D-AAAAAAAAAAAAA" (string/format "%c%c%c" (+ 65 (div i 26)) (+ 65 (% i 26)) 65) "-b.md")
                    1048000))
        (def c (run dir "check"))
        (check (string/find "past the 64 MiB one command may read" (c :stdout)) (c :stdout))))))

# Fills `folder` with empty records (ids start with `prefix`) up to `total` entries. They are links
# to one file, so that the entries cost the tmpfs no inodes.
(defn many-files [folder prefix total]
  (os/mkdir folder)
  (def source (string folder "/" prefix "-AAAAAAAAAAAAAAAA-source.md"))
  (spit source "")
  (for i 0 (- total (length (os/dir folder)))
    (os/link source (string folder "/" prefix "-" (string/format "%c%c%c%c" (+ 65 (div i 17576)) (+ 65 (% (div i 676) 26)) (+ 65 (% (div i 26) 26)) (+ 65 (% i 26)))
                            "BBBBBBBBBBBB-e.md"))))

# One setup for the whole budget: a folder past it goes through the same check as one that
# does not fit what is left.
(test "the entry budget is one per command: a folder that does not fit is a problem, not a cut list, and says why"
  (fn []
    (with-repo
      (fn [dir]
        (many-files (string dir "/.work/decisions") "D" 49990)
        (many-files (string dir "/.work/backlog") "B" 20)
        # 50,000 entries are read in about 5 s, more on a busy machine.
        (def slow {:deadline 120})
        (def c (run-with slow dir "check"))
        (check (not= 0 (c :status)) "check passed")
        (check (string/find "backlog: not read: its 20 entries do not fit, as this command already listed 49991 of its 50000 (largest: decisions 49990)" (c :stdout)) (c :stdout))
        (check (not (string/find "decisions: not read" (c :stdout))) (c :stdout))
        (check (not (string/find "learnings: not read" (c :stdout))) (c :stdout))
        (def ids (map |($ "id") ((json/decode ((ok (run-with slow dir "status" "--json")) :stdout)) "records")))
        (check (empty? (filter |(string/has-prefix? "B-" $) ids)) "an item of the dropped folder was listed")
        (check (find |(string/has-prefix? "L-" $) ids) "a folder that fits was not read")))))

(test "dig does not follow a link inside closed/"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (def root (string mine "/w"))
          (git-in dir "config" "dev-proc.root" root)
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (ok (run dir "close" task))
          (symlink ".." (string root "/closed/loop"))
          (check (string/find "# task/private" ((ok (run dir "dig" task)) :stdout))))))))

(test "new --from keeps the backlog item when the folder cannot be made"
  (fn []
    (with-repo
      (fn [dir]
        (def outside (tmp-dir))
        (defer (sh/rm outside)
          (def item (string/trim ((ok (run dir "record" "backlog" "Idea" "--id")) :stdout)))
          (symlink outside (string dir "/.work/wave"))
          (def r (run dir "new" "wave" "w" "--from" item "--owner" "BR"))
          (check (not= 0 (r :status)))
          (check (string/find ".work/wave: is a symlink" (r :stderr)) (r :stderr))
          (check (os/stat (record-file dir "backlog" item)) "the item was deleted")
          (check (empty? (os/dir outside))))))))

(test "record --supersedes writes nothing when closed/ is a link"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (def outside (tmp-dir))
        (defer (do (sh/rm mine) (sh/rm outside))
          (def root (string mine "/w"))
          (git-in dir "config" "dev-proc.root" root)
          (ok (run dir "init"))
          (def old (string/trim ((ok (run dir "record" "decision" "Old call" "--read-if" "x" "--id")) :stdout)))
          (symlink outside (string root "/closed"))
          (def r (run-with {:in (FILLED-BODIES "decision")} dir "record" "decision" "New call" "--read-if" "x" "--supersedes" old "--body" "-"))
          (check (not= 0 (r :status)))
          (check (= 1 (length (os/dir (string root "/decisions")))) "a record was written or lost")
          (check (empty? (os/dir outside))))))))

(test "the byte budget is one per command, not one per root"
  (fn []
    (with-repo
      (fn [dir]
        (os/mkdir (string dir "/sub"))
        (ok (run (string dir "/sub") "init"))
        (os/mkdir (string dir "/sub/.work/decisions"))
        (each work [".work" "sub/.work"]
          (for i 0 34
            (big-file (string dir "/" work "/decisions/D-AAAAAAAAAAAAAAA" (string/format "%c" (+ 65 i)) "-b.md") 1048000)))
        (def c (run dir "check"))
        (check (string/find "past the 64 MiB one command may read" (c :stdout)) (c :stdout))))))

(def MIB-BYTES (* 1024 1024))

(defn dir-bytes [dir]
  (sum (seq [f :in (os/dir dir)] (or (os/stat (string dir "/" f) :size) 0))))

# The new unit is read back to run its gate. Re-reading the whole root would charge every document
# twice, so a root past half the budget must still leave the new unit readable.
(test "new --execute does not read the whole work dir a second time"
  (fn []
    (with-repo
      (fn [dir]
        (def records (+ (dir-bytes (string dir "/.work/decisions")) (dir-bytes (string dir "/.work/learnings"))))
        (os/mkdir (string dir "/.work/project"))
        (defn big-unit [name bytes]
          (def udir (string dir "/.work/project/U-AAAAAAAAAAAAAA" name "-big"))
          (os/mkdir udir)
          (big-file (string udir "/STATE.md") (- bytes 32)))
        # Units are read before records and before the new one. 62 of exactly 1 MiB, then a last one sized
        # to leave 1 MiB and 100 bytes after the first load: a second pass over the root takes one of the
        # big ones and leaves the new unit 100 bytes, which is not enough.
        (for i 0 62 (big-unit (string/format "%02d" i) MIB-BYTES))
        (big-unit "zz" (- MIB-BYTES records 100))
        (def r (run dir "new" "task" "big" "--execute" "--owner" "me" "--criterion" "done" "--json"))
        (check (= 0 (r :status)) (r :stderr))
        (check (string/find "\"phase\": \"execute\"" (string (r :stdout))) (r :stdout))))))

(test "a command that needs a work dir exits 3 with nothing on stdout where there is none, in a repo or not"
  (fn []
    (def bare (tmp-dir))
    (def repo (tmp-dir))
    (defer (do (sh/rm bare) (sh/rm repo))
      (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))) "git init failed")
      (each [where dir] [["outside a repo" bare] ["in a repo" repo]]
        (each args [["status"] ["status" "--json"] ["status" "--json" "--detail"] ["note" "U-X" "next" "t"]
                    ["new" "task" "t"] ["phase" "U-X" "execute"] ["record" "backlog" "t"] ["dig" "U-X"]
                    ["check"] ["find" "anything"] ["find" "anything" "--json"]]
          (def r (run dir ;args))
          (def what (string where ": " (string/join args " ")))
          (check (= 3 (r :status)) (string what " exited " (r :status)))
          (check (= "" (r :stdout)) (string what " printed on stdout"))
          (check (string/find "no work dir" (r :stderr)) (string what ": " (r :stderr))))))))

(test "a reference that names nothing active exits 4, with nothing on stdout; a malformed or ambiguous one exits 2"
  (fn []
    (with-repo
      (fn [dir]
        (def unit "U-AAAAAAAAAAAAAAAA")
        (def gone "D-AAAAAAAAAAAAAAAA")
        (def real (new-id dir "task" "real" "--execute"))
        (defn exits [code what & args]
          (def r (run dir ;args))
          (check (= code (r :status)) (string what ": exited " (r :status) ", wanted " code ": " (r :stderr)))
          (check (= "" (r :stdout)) (string what ": printed on stdout")))
        (each [what args]
              [["status by id" ["status" unit]] ["status by label" ["status" "task/none"]]
               ["status of a record" ["status" gone]] ["status --json" ["status" unit "--json"]]
               ["note" ["note" unit "next" "x"]] ["note by label" ["note" "task/none" "next" "x"]]
               ["phase" ["phase" unit "execute"]] ["rescope" ["rescope" unit "--name" "x"]]
               ["rescope --parent" ["rescope" real "--parent" unit]]
               ["close" ["close" unit]] ["close --decision" ["close" real "--scrap" "--decision" gone]]
               ["new --parent" ["new" "task" "child" "--parent" unit]]
               ["new --from" ["new" "task" "child" "--from" "B-AAAAAAAAAAAAAAAA"]]
               ["record --supersedes" ["record" "decision" "Newer" "--supersedes" gone]]]
          (exits 4 what ;args))
        (each [what args]
              [["status, malformed id" ["status" "U-short"]] ["status, a bare word" ["status" "nothing"]]
               ["note, malformed id" ["note" "U-short" "next" "x"]]
               ["status, a path" ["status" "foo/bar"]] ["status, ./x/y" ["status" "./x/y"]]
               ["status, a bad label" ["status" "task/Bad Name"]]
               ["new --parent, malformed" ["new" "task" "child" "--parent" "U-short"]]
               ["record --supersedes, malformed" ["record" "decision" "Newer" "--supersedes" "D-short"]]]
          (exits 2 what ;args))
        # Two units with one label, as a merge of two branches can leave.
        (check (= 0 (os/execute ["cp" "-r" (string dir "/.work/task/" real "-real") (string dir "/.work/task/U-BBBBBBBBBBBBBBBB-real")] :p)))
        (exits 2 "ambiguous label" "status" "task/real")))))

(test "a recorded parent that is no longer active is a failure, exit 2, not a name the user gave"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "par" "--execute"))
        (def child (new-id dir "task" "kid" "--parent" parent "--execute"))
        (sh/rm (string dir "/.work/slice/" parent "-par"))
        (def r (run dir "rescope" child "--name" "kid2"))
        (check (= 2 (r :status)) (string "exited " (r :status) ": " (r :stderr)))
        (check (string/find "recorded parent" (r :stderr)) (r :stderr))
        (check (= "" (r :stdout)))
        (check (= 0 ((run dir "rescope" child "--name" "kid2" "--parent" "none") :status)) "--parent none still works")))))

(test "close --scrap --decision names a record that is not a decision: exit 2 with the kind said"
  (fn []
    (with-repo
      (fn [dir]
        (def u (new-id dir "task" "scrapped" "--execute"))
        (def learning (string/trim ((run dir "record" "learning" "A lesson" "--read-if" "x" "--id") :stdout)))
        (def r (run dir "close" u "--scrap" "--decision" learning))
        (check (= 2 (r :status)) (string "exited " (r :status) ": " (r :stderr)))
        (check (string/find (string learning " is not a decision") (r :stderr)) (r :stderr))))))

(test "failures other than a missing work dir keep their exit codes"
  (fn []
    (with-repo
      (fn [dir]
        (check (= 0 ((run dir "record" "decision" "Dangling" "--read-if" "x" "--ref" "no/such/path#sym") :status)) "recording the dangling ref")
        (check (= 1 ((run dir "check") :status)) "check finding errors")
        (check (= 2 ((run dir "frobnicate") :status)) "unknown command")
        (check (= 2 ((run dir "note" "x") :status)) "bad arguments")
        (check (= 2 ((run dir "--root" (string dir "/missing") "status") :status)) "--root that does not exist")))))

(test ".dev-proc.toml naming a missing work_dir is no work dir, exit 3"
  (fn []
    (def repo (tmp-dir))
    (defer (sh/rm repo)
      (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))) "git init failed")
      (spit (string repo "/.dev-proc.toml") "work_dir = \".tasks\"\n")
      (def r (run repo "status"))
      (check (= 3 (r :status)) (string "exited " (r :status) ": " (r :stderr)))
      (check (= "" (r :stdout)) "printed on stdout"))))

(test "a named root that does not exist is a failure, exit 2, not no work dir"
  (fn []
    (def repo (tmp-dir))
    (defer (sh/rm repo)
      (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))) "git init failed")
      (def missing (string repo "/missing-root"))
      (def env (run-with {:env {"DEV_PROC_ROOT" missing}} repo "status"))
      (check (= 2 (env :status)) (string "DEV_PROC_ROOT exited " (env :status) ": " (env :stderr)))
      (git-in repo "config" "dev-proc.root" missing)
      (each args [["status"] ["check"] ["find" "anything"]]
        (def cfg (run repo ;args))
        (check (= 2 (cfg :status)) (string "dev-proc.root, " (string/join args " ") " exited " (cfg :status) ": " (cfg :stderr)))))))

(test "a repo whose only root is an out-of-band dev-proc.root has a work dir: check passes, the hook is silent"
  (fn []
    (def repo (tmp-dir))
    (def mine (tmp-dir))
    (defer (do (sh/rm repo) (sh/rm mine))
      (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))) "git init failed")
      (git-in repo "config" "dev-proc.root" (string mine "/my-work"))
      (ok (run repo "init"))
      (def c (run repo "check"))
      (check (= 0 (c :status)) (c :stderr))
      (check (string/find "ok (1 root)" (c :stdout)) (c :stdout))
      (def h (run-with {:env {"DEV_PROC_STRICT" "1"}} repo "check" "--staged" "--hook"))
      (check (= 0 (h :status)) (h :stderr))
      (check (= "" (string (h :stdout) (h :stderr))) (string "hook printed: " (h :stdout) (h :stderr))))))

(test "the commit hooks stay silent and exit 0 in a repo with no work dir, strict or not"
  (fn []
    (def repo (tmp-dir))
    (defer (sh/rm repo)
      (check (= 0 (os/proc-wait (os/spawn ["git" "-C" repo "init" "-q"] :p))) "git init failed")
      (def msg (string repo "/msg"))
      (spit msg "a commit\n")
      (each strict [nil "1"]
        (def env (if strict {"DEV_PROC_STRICT" strict} {}))
        (each args [["check" "--staged" "--hook"] ["check-msg" msg]]
          (def r (run-with {:env env} repo ;args))
          (def what (string (string/join args " ") (if strict " (strict)" "")))
          (check (= 0 (r :status)) (string what " exited " (r :status) ": " (r :stderr)))
          (check (= "" (string (r :stdout) (r :stderr))) (string what " printed: " (r :stdout) (r :stderr))))))))

(test "--help prints the command's own usage where it has one, else the main help, and exits 0"
  (fn []
    (each [args text] [[["find" "--help"] dp/FIND-HELP] [["report" "-h"] dp/REPORT-HELP]
                       [["note" "--help"] dp/HELP] [["status" "--help"] dp/HELP]]
      (def r (run-with {} (os/cwd) ;args))
      (check (= 0 (r :status)) (string (string/join args " ") " exited " (r :status) ": " (r :stderr)))
      (check (= (string text "\n") (r :stdout)) (string (string/join args " ") " printed " (r :stdout))))))

(test "the flags commands list and the flags with a kind are the same set"
  (fn []
    (def listed @{})
    (each command dp/COMMANDS (each flag (command :flags) (put listed flag true)))
    (each flag dp/COMMON-FLAGS (put listed flag true))
    (each flag (keys dp/ENV-OPTIONS) (put listed flag true))
    (each flag (keys listed) (check (dp/FLAGS flag) (string "no kind for --" flag)))
    (each flag (keys dp/FLAGS) (check (listed flag) (string "--" flag " is used by no command")))))

(defn decision-files [dir] (sort (os/dir (string dir "/.work/decisions"))))

(test "--supersedes accumulates when repeated, in comma form, and mixed"
  (fn []
    (each [what spell] [["repeated" (fn [a b _] [a b])] ["commas" (fn [a b _] [(string a "," b)])]
                        ["mixed" (fn [a b c] [(string a ", " b) c])]]
      (with-repo
        (fn [dir]
          (def [a b c] (map |(record-decision dir (string "Old " $)) ["a" "b" "c"]))
          (commit-all dir)
          (def values (spell a b c))
          (def listed (if (= what "mixed") [a b c] [a b]))
          (def new (record-decision dir "New call" ;(mapcat |["--supersedes" $] values)))
          (def kept (decision-files dir))
          (each id listed
            (check (empty? (filter |(string/has-prefix? id $) kept)) (string what ": " id " is left")))
          (def text (string (slurp (string dir "/.work/decisions/" (first (filter |(string/has-prefix? new $) kept))))))
          (each id listed (check (string/find id text) (string what ": " id " not listed"))))))))

(test "new takes --owner and --with repeated"
  (fn []
    (with-repo
      (fn [dir]
        (ok (run dir "new" "task" "multi" "--owner" "BR" "--owner" "claude,codex" "--with" "design" "--with" "plan"))
        (def j (json/decode (string ((ok (run dir "status" "task/multi" "--json")) :stdout))))
        (check (deep= (j "owner") @["BR" "claude" "codex"]) (string/format "%q" (j "owner")))
        (check (deep= (j "files") @["DESIGN.md" "PLAN.md" "STATE.md"]) (string/format "%q" (j "files")))))))

(test "a flag that takes one value, given twice, is a usage error that creates nothing"
  (fn []
    (with-repo
      (fn [dir]
        (def real (new-id dir "task" "real"))
        (def before (os/dir (string dir "/.work")))
        (each [flag args]
              [["parent" ["new" "task" "x" "--parent" real "--parent" real]]
               ["purpose" ["new" "task" "x" "--purpose" "a" "--purpose" "b"]]
               ["from" ["new" "task" "x" "--from" "B-AAAAAAAAAAAAAAAA" "--from" "B-BBBBBBBBBBBBBBBB"]]
               ["body" ["record" "learning" "x" "--read-if" "y" "--body" "a" "--body" "b"]]
               ["body-file" ["record" "learning" "x" "--read-if" "y" "--body-file" "a" "--body-file" "b"]]
               ["decision" ["close" real "--scrap" "--decision" "D-AAAAAAAAAAAAAAAA" "--decision" "D-BBBBBBBBBBBBBBBB"]]
               ["since" ["report" "--since" "1 day ago" "--since" "2 days ago"]]
               ["type" ["rescope" real "--type" "slice" "--type" "wave"]]
               ["name" ["rescope" real "--name" "a" "--name" "b"]]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string "--" flag ": exited " (r :status) ": " (r :stderr)))
          (check (string/find (string "--" flag " given twice") (r :stderr)) (r :stderr))
          (check (= "" (r :stdout))))
        (check (deep= before (os/dir (string dir "/.work"))))
        (check (= 1 (length (os/dir (string dir "/.work/learnings")))) "a learning was written")
        (check (os/stat (string dir "/.work/task/" real "-real")) "the unit was changed")))))

(test "an item named twice across repeated list flags is kept once"
  (fn []
    (with-repo
      (fn [dir]
        (ok (run dir "new" "task" "dup" "--owner" "a,b" "--owner" "a" "--with" "design" "--with" "design,plan"))
        (def j (json/decode (string ((ok (run dir "status" "task/dup" "--json")) :stdout))))
        (check (deep= (j "owner") @["a" "b"]) (string/format "%q" (j "owner")))
        (check (deep= (j "files") @["DESIGN.md" "PLAN.md" "STATE.md"]) (string/format "%q" (j "files")))
        (def old (string ((ok (run dir "record" "decision" "old" "--read-if" "x" "--id")) :stdout)))
        (commit-all dir)
        (def r (ok (run dir "record" "decision" "new" "--read-if" "x" "--supersedes" (string/trim old) "--supersedes" (string/trim old) "--json")))
        (check (= 1 (length ((json/decode (string (r :stdout))) "superseded"))) (r :stdout))))))

(test "--root given twice, and the --flag=value spelling given twice, are usage errors"
  (fn []
    (with-repo
      (fn [dir]
        (each [flag args] [["root" ["status" "--root" "/a" "--root" "/b"]]
                           ["parent" ["new" "task" "x" "--parent=U-AAAAAAAAAAAAAAAA" "--parent=U-BBBBBBBBBBBBBBBB"]]
                           ["purpose" ["new" "task" "x" "--purpose=a" "--purpose" "b"]]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string "--" flag ": exited " (r :status) ": " (r :stderr)))
          (check (string/find (string "--" flag " given twice") (r :stderr)) (r :stderr))
          (check (= "" (r :stdout))))))))

# ---------- directives

(def O1 "O-AAAAAAAAAAAAAAAA")
(def O2 "O-BBBBBBBBBBBBBBBB")
(def U1 "U-CCCCCCCCCCCCCCCC")

(defn directive-line
  [id verb on checkout &opt extra by]
  (json/encode {"time" "2026-11-19T08:02:11Z" "by" (or by "worker") "target" id "kind" "directive"
                "payload" (merge {"verb" verb "on" on "checkout" checkout} (or extra {}))}))

(defn withdraw-line [id]
  (json/encode {"time" "t" "by" "worker" "target" id "kind" "lifecycle" "payload" {"state" "withdrawn"}}))

(test "the reader skips and counts what cannot count, and keeps the rest"
  (fn []
    (def good (directive-line O1 "phase" U1 "/x" {"from" "initialize" "to" "execute"}))
    (def long (directive-line O2 "note" U1 "/x" {"text" (string/repeat "a" 9000)}))
    (def text (string/join [good "{bad" (withdraw-line O2) good
                            (json/encode {"target" 7}) long
                            (directive-line "O-DDDDDDDDDDDDDDDD" "phase" U1 "/x" {"from" "x" "to" "bogus"})
                            "" "{\"torn\":"] "\n"))
    (def r (dirs/parse text))
    (check (= 1 (length (r :directives))) (string/format "%q" (r :directives)))
    (check (= {:torn 1 :malformed 1 :early 1 :duplicate 1 :over-long 1 :wrong-typed 2} (table/to-struct (r :skipped)))
           (string/format "%q" (r :skipped)))
    (check (= "7 lines skipped (1 torn, 1 malformed, 2 wrong-typed, 1 over-long, 1 second directive for an id, 1 lifecycle before its directive)"
              (dirs/skipped-summary (r :skipped))))))

(test "a lifecycle line after its directive withdraws it; note and by print escaped"
  (fn []
    (def r (dirs/parse (string (directive-line O1 "note" U1 "/x" {"text" "a\nb\e[31m"} "worker") "\n" (withdraw-line O1) "\n")))
    (def d (first (r :directives)))
    (check (d :withdrawn))
    (check (= "note U-CCCCCCCCCCCCCCCC \"a\\x0ab\\x1b[31m\"" (dirs/summary d)) (dirs/summary d))
    (check (= "a\\x0a" (dirs/escape "a\n")))))

(def LOCKED {:uid 0 :user "root" :gid 0 :perm 8r755 :kind :directory})

(defn walk-entries [&opt overrides]
  (def base [(merge LOCKED {:path "/"}) (merge LOCKED {:path "/accounts"})
             (merge LOCKED {:path "/accounts/me" :uid 1000 :user "me" :gid 1000 :perm 8r700})
             (merge LOCKED {:path "/accounts/me/chan" :uid 1000 :user "me" :gid 5 :perm 8r750})
             {:path "/accounts/me/chan/d.jsonl" :uid 1000 :user "me" :gid 5 :perm 8r660 :kind :file}])
  (map (fn [e] (merge e (get overrides (e :path) {}))) base))

(test "the path walk trusts only the owner's closed folders and a 0660 file of the group"
  (fn []
    (check (nil? (dirs/path-problem (walk-entries))))
    (defn problem [overrides] (dirs/path-problem (walk-entries overrides)))
    (def agent-owned (problem {"/accounts/me/chan" {:uid 1001 :user "agent"}}))
    (check (and agent-owned (string/find "step 2" agent-owned) (string/find "not the owner" agent-owned)) (string agent-owned))
    (def group-writable (problem {"/accounts/me" {:perm 8r770}}))
    (check (and group-writable (string/find "not sticky" group-writable) (string/find "step 1" group-writable)) (string group-writable))
    (check (nil? (problem {"/accounts/me" {:perm 8r1777}})) "a sticky folder is fine")
    (check (problem {"/accounts" {:perm 8r775}}) "root's folder open to group")
    (check (problem {"/accounts/me" {:uid 1001 :user "other"}}) "a third user below the owner")
    (def wrong-mode (problem {"/accounts/me/chan/d.jsonl" {:perm 8r666}}))
    (check (and wrong-mode (string/find "mode 666" wrong-mode) (string/find "step 3" wrong-mode)) (string wrong-mode))
    (def wrong-group (problem {"/accounts/me/chan/d.jsonl" {:gid 6}}))
    (check (and wrong-group (string/find "folder's group" wrong-group)) (string wrong-group))
    (check (problem {"/accounts/me/chan/d.jsonl" {:uid 1001 :user "agent"}}) "file of another user")
    (check (problem {"/accounts/me/chan/d.jsonl" {:kind :other}}) "not a regular file")))

(test "a missing file is a problem that names the setup step"
  (fn []
    (def [entries why] (dirs/inspect "/nonexistent-dev-proc-test/none.jsonl"))
    (check (and (nil? entries) (string/find "step 2" why)) (string why))))

(defn world-with [&opt over]
  (merge {:history true :commit (fn [_] nil) :mark (fn [_] nil) :gone (fn [_] false) :checkout "/x"
          :linked false :orphaned (fn [_] false) :why-stale (fn [_] nil) :why-blocked (fn [_] nil)}
         (or over {})))

(defn state-of [text over &opt which]
  (def ds ((dirs/parse text) :directives))
  (def found (dirs/states ds (world-with over)))
  (get-in found [(or which 0) 1]))

(def PHASE (string (directive-line O1 "phase" U1 "/x" {"from" "initialize" "to" "execute"}) "\n"))

(test "every state is derived by its rule, the first match winning"
  (fn []
    (def drop (string (directive-line O1 "drop" "B-CCCCCCCCCCCCCCCC" "/x") "\n"))
    (def twice (string PHASE (directive-line O2 "phase" U1 "/x" {"from" "execute" "to" "finalize"}) "\n"))
    (def two-notes (string (directive-line O1 "note" U1 "/x" {"text" "a"}) "\n"
                           (directive-line O2 "note" U1 "/x" {"text" "b"}) "\n"))
    (def two-releases (string (directive-line O1 "release" U1 "/x" {"from" "owner"}) "\n"
                              (directive-line O2 "release" U1 "/x" {"from" "owner"}) "\n"))
    (each [name want text over which]
      [["pending" :pending PHASE {}]
       ["pending in a linked worktree" :pending-main PHASE {:linked true}]
       ["applied by trailer" :applied PHASE {:commit (fn [_] "abc1234")}]
       ["applied by mark, no history" :applied PHASE {:history false :mark (fn [_] :active)}]
       ["applied-uncommitted by mark" :applied-uncommitted PHASE {:mark (fn [_] :active)}]
       ["applied-uncommitted drop" :applied-uncommitted drop {:gone (fn [_] true)}]
       ["applied-unfinished" :applied-unfinished drop {:history false :mark (fn [_] :active)}]
       ["applied drop, archived" :applied drop {:history false :mark (fn [_] :closed)}]
       ["withdrawn" :withdrawn (string PHASE (withdraw-line O1) "\n") {}]
       ["superseded" :superseded twice {}]
       ["the later one pending" :pending twice {} 1]
       ["superseded release" :superseded two-releases {}]
       ["notes do not supersede" :pending two-notes {}]
       ["unknown, before stale" :unknown PHASE {:mark (fn [_] :unknown) :why-unknown (fn [_] "not read") :why-stale (fn [_] "it moved")}]
       ["stale" :stale PHASE {:why-stale (fn [_] "it moved")}]
       ["blocked" :blocked PHASE {:why-blocked (fn [_] "the gate")}]
       ["orphaned" :orphaned PHASE {:checkout "/y" :orphaned (fn [_] true)}]
       ["elsewhere" :elsewhere PHASE {:checkout "/y"}]]
      (def got (state-of text over which))
      (check (= want got) (string name ": wanted " want ", got " got)))))

(test "the mark is a whole line, not an id mentioned in a note"
  (fn []
    (check (dirs/marked? (string "- owner (" O1 "): moved\n") O1))
    (check (dirs/marked? (string "owner (" O1 "): moved") O1))
    (check (not (dirs/marked? (string "see " O1 "\nthe owner (" O1 "): x") O1)))))

(defn directives-env [dir file]
  {:env {"PATH" (os/getenv "PATH") "HOME" (os/getenv "HOME") "GIT_CONFIG_GLOBAL" "/dev/null"
         "GIT_CONFIG_NOSYSTEM" "1" "DEV_PROC_DIRECTIVES" file}})

(test "without the setting status says nothing and directives exits nonzero naming it"
  (fn []
    (with-repo
      (fn [dir]
        (def s (run dir "status"))
        (check (not (string/find "directive" (s :stdout))) (s :stdout))
        (def j (json/decode (string ((run dir "status" "--json") :stdout)) true true))
        (check (nil? (j :directives)) "no channel in JSON")
        (check (empty? (j :directive_list)))
        (def d (run dir "directives"))
        (check (not= 0 (d :status)))
        (check (string/find "dev-proc.directives" (d :stderr)) (d :stderr))))))

(test "a channel in a folder others can write is a problem line in status and check, never an empty list"
  (fn []
    (with-repo
      (fn [dir]
        (def file (string dir "/directives.jsonl"))
        (spit file "")
        (def env (directives-env dir file))
        (def s (run-with env dir "status"))
        (check (string/find "step" (s :stdout)) (s :stdout))
        (check (string/find "⚠" (s :stdout)) (s :stdout))
        (def c (run-with env dir "check"))
        (check (not= 0 (c :status)) (string (c :stdout) (c :stderr)))
        (check (not= 0 ((run-with env dir "directives") :status)))
        (def hook (run-with env dir "check" "--hook"))
        (check (not (string/find "directives" (string (hook :stderr)))) "a hook is never blocked over the channel")))))

# The user's home directory, even under `env -i` where HOME is unset: needed for tests that build
# a directives channel trusted by `dirs/path-problem` (which refuses /tmp) or an orphaned checkout
# under a folder this user owns.
(def user-home
  (or (let [h (os/getenv "HOME")] (when (and h (not (empty? h))) h))
      (try
        (let [p (os/spawn ["id" "-u"] :p {:out :pipe})
              uid (string/trim (string (or (ev/read (p :out) :all) "")))]
          (when (and (= 0 (os/proc-wait p)) (not (empty? uid)))
            (or (try
                  (let [g (os/spawn ["getent" "passwd" uid] :p {:out :pipe})
                        line (string/trim (string (or (ev/read (g :out) :all) "")))]
                    (when (= 0 (os/proc-wait g))
                      (let [h (get (string/split ":" line) 5)]
                        (when (and h (not (empty? h))) h))))
                  ([_] nil))
                (when (os/stat "/etc/passwd")
                  (some (fn [line]
                          (let [parts (string/split ":" line)]
                            (when (= (get parts 2) uid)
                              (let [h (get parts 5)] (when (and h (not (empty? h))) h)))))
                        (string/split "\n" (string (slurp "/etc/passwd"))))))))
        ([_] nil))
      (os/cwd)))

# A channel that passes the walk must sit under a folder this user owns whose parents are root's
# and closed to group and others (a channel in /tmp never passes); the file takes its folder's
# group, so no particular group is needed.
(defn channel-home [lines f]
  (let [dir (string user-home "/.dev-proc-test-" (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))
        file (string dir "/directives.jsonl")]
    (os/mkdir dir)
    (os/chmod dir 8r750)
    (defer (sh/rm dir)
      (spit file (string (string/join lines "\n") "\n"))
      (os/chmod file 8r660)
      (f file))))

(test "a trusted channel shows each state in status, status <unit>, status --json and directives"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "task" "work"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "work")
        (def main (string (os/realpath dir)))
        (channel-home [(directive-line O1 "note" id main {"text" "hello\nthere"} "claimed-owner")
                       (directive-line O2 "note" id "/elsewhere/checkout" {"text" "later"})
                       "{torn"
                       ""]
          (fn [file]
            (def env (directives-env dir file))
            (def s (run-with env dir "status"))
            (check (string/find "directives: 1 pending, 1 elsewhere" (s :stdout)) (s :stdout))
            (def u (run-with env dir "status" id))
            (check (string/find O1 (u :stdout)) (u :stdout))
            (check (string/find "hello\\x0athere" (u :stdout)) "the note is escaped")
            (check (string/find "by claimed-owner (claimed)" (u :stdout)) "by is shown as a claim")
            (def j (json/decode (string ((run-with env dir "status" "--json") :stdout)) true))
            (check (= main (j :checkout)) (string (j :checkout)))
            (check (= file (get-in j [:directives :file])))
            (check (= "env" (get-in j [:directives :source])))
            (check (= "pending elsewhere" (string/join (map |($ :state) (j :directive_list)) " ")) (string/format "%q" (j :directive_list)))
            (def l (run-with env dir "directives"))
            (check (= 0 (l :status)) (l :stderr))
            (check (string/find "1 line skipped" (string (l :stderr) (l :stdout))))
            (def js (json/decode (string ((run-with env dir "directives" "--all" "--json") :stdout)) true))
            (check (= 2 (length (js :directives))) "those of this checkout, and those about targets of this work dir")))))))

(test "the global git config names the channel, and --directives overrides it"
  (fn []
    (with-repo
      (fn [dir]
        (def config (string dir "-gitconfig"))
        (spit config "[dev-proc]\n\tdirectives = /nonexistent-dev-proc-test/a.jsonl\n")
        (defer (os/rm config)
          (def env {:env {"PATH" (os/getenv "PATH") "HOME" (os/getenv "HOME") "GIT_CONFIG_GLOBAL" config "GIT_CONFIG_NOSYSTEM" "1"}})
          (def j (json/decode (string ((run-with env dir "status" "--json") :stdout)) true))
          (check (= "git-config" (get-in j [:directives :source])) (string/format "%q" (j :directives)))
          (def f (json/decode (string ((run-with env dir "status" "--json" "--directives" "/nonexistent-dev-proc-test/b.jsonl") :stdout)) true))
          (check (= "flag" (get-in f [:directives :source])))
          (check (= "/nonexistent-dev-proc-test/b.jsonl" (get-in f [:directives :file]))))))))

(test "a clone's own config cannot name the channel"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.directives" "/nonexistent-dev-proc-test/a.jsonl")
        (def s (run dir "status"))
        (check (not (string/find "directive" (s :stdout))) (s :stdout))
        (check (not= 0 ((run dir "directives") :status)))))))

(test "check-msg accepts a well-formed Directive: trailer and warns on a malformed one; trailers and dig find it"
  (fn []
    (with-repo
      (fn [dir]
        (def msg (string dir "/msg"))
        (spit msg (string "x\n\nDirective: " O1 "\n"))
        (def ok-run (run dir "check-msg" msg))
        (check (not (string/find "Directive" (string (ok-run :stderr) (ok-run :stdout)))) (ok-run :stderr))
        (spit msg "x\n\nDirective: nonsense\n")
        (def bad (run dir "check-msg" msg))
        (check (string/find "not a directive id" (string (bad :stderr) (bad :stdout))) (string (bad :stderr) (bad :stdout)))
        (spit (string dir "/f") "1")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "applied\n\nDirective: " O1))
        (def d (run dir "dig" O1))
        (check (= 0 (d :status)) (d :stderr))
        (check (string/find "applied" (d :stdout)) (d :stdout))
        (check (not= 0 ((run dir "dig" O2) :status)))))))

(test "a control character in checkout or a phase's from skips the line; quotes in a note cannot fake the line"
  (fn []
    (def bad-checkout (directive-line O1 "note" U1 "/x\e[31m" {"text" "a"}))
    (def bad-from (directive-line O2 "phase" U1 "/x" {"from" "init\nx" "to" "execute"}))
    (def r (dirs/parse (string bad-checkout "\n" bad-from "\n")))
    (check (empty? (r :directives)) (string/format "%q" (r :directives)))
    (check (= 2 (get-in r [:skipped :wrong-typed])) (string/format "%q" (r :skipped)))
    (def sneaky (first ((dirs/parse (string (directive-line O1 "note" U1 "/x" {"text" "x\" by owner (claimed) \\"}) "\n")) :directives)))
    (check (= "note U-CCCCCCCCCCCCCCCC \"x\\\" by owner (claimed) \\\\\"" (dirs/summary sneaky)) (dirs/summary sneaky))
    (check (= "a\\\"b\\\\c\\x1b" (dirs/escape "a\"b\\c\e")))))

(test "a channel over the byte cap is a problem line, not an empty list"
  (fn []
    (with-repo
      (fn [dir]
        (channel-home [(string/repeat "a" (+ dirs/FILE-CAP 1))]
          (fn [file]
            (def s (run-with (directives-env dir file) dir "status"))
            (check (string/find "⚠" (s :stdout)) (s :stdout))
            (check (not= 0 ((run-with (directives-env dir file) dir "directives") :status)))))))))

(test "status names a channel the setting does not name; a bare repo is a channel problem"
  (fn []
    (with-repo
      (fn [dir]
        (channel-home [""]
          (fn [file]
            (def env (directives-env dir file))
            (def s (run-with env dir "status"))
            (check (string/find (string "directives channel: " file " (from DEV_PROC_DIRECTIVES)") (s :stdout)) (s :stdout))
            (def f (run dir "status" "--directives" file))
            (check (string/find "(from --directives)" (f :stdout)) (f :stdout))))))
    # a linked work tree of a bare repo has no main work tree to apply anything in
    (with-repo
      (fn [dir]
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "x")
        (def home (tmp-dir))
        (defer (sh/rm home)
          (git-in dir "clone" "-q" "--bare" dir (string home "/bare.git"))
          (git-in (string home "/bare.git") "worktree" "add" "--detach" (string home "/wt"))
          (def env (directives-env home "/nonexistent-dev-proc-test/a.jsonl"))
          (def r (run-with env (string home "/wt") "directives"))
          (check (not= 0 (r :status)))
          (check (string/find "no main work tree" (string (r :stderr) (r :stdout))) (string (r :stderr) (r :stdout))))))))

(test "trailers prints Directive: only for an applied change that is staged"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "task" "work" "--execute"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "work")
        (def main (string (os/realpath dir)))
        (channel-home [(directive-line O1 "note" id main {"text" "hi"})]
          (fn [file]
            (def env (directives-env dir file))
            (def state (unit-file dir (string "task/work")))
            (spit state (string (slurp state) "\n## Notes\n- owner (" O1 "): hi\n"))
            (check (string/find "## Notes\n- owner" (slurp state)) "the mark is in Notes")
            (check (not (string/find (string "Directive: " O1) ((run-with env dir "trailers") :stdout))) "unstaged")
            (git-in dir "add" "-A")
            (check (string/find (string "Directive: " O1) ((run-with env dir "trailers") :stdout)) "staged")))))))

(test "without history, a mark in a closed unit still reads applied (Notes and legacy Log)"
  (fn []
    (each [heading] [["Notes"] ["Log"]]
      (with-repo
        (fn [dir]
          (git-in dir "config" "dev-proc.root" ".mine")
          (spit (string dir "/.git/info/exclude") ".mine/\n")
          (ok (run dir "init"))
          (def id (new-id dir "task" "private" "--execute"))
          (def main (string (os/realpath dir)))
          (channel-home [(directive-line O1 "note" id main {"text" "hi"})]
            (fn [file]
              (def env (directives-env dir file))
              (def state (string dir "/.mine/task/" id "-private/STATE.md"))
              (spit state (string (slurp state) "\n## " heading "\n- owner (" O1 "): hi\n"))
              (ok (run dir "phase" id "finalize"))
              (ok (run dir "close" id))
              (def j (json/decode (string ((run-with env dir "directives" "--all" "--json") :stdout)) true))
              (check (= "applied" (string/join (map |($ :state) (j :directives)) " "))
                     (string heading ": " (string/format "%q" (j :directives)))))))))))

(test "without history, a target whose own archived document is not read is unknown, not stale"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (ok (run dir "init"))
        (def id (new-id dir "task" "private" "--execute"))
        (def main (string (os/realpath dir)))
        (channel-home [(directive-line O1 "note" id main {"text" "hi"})]
          (fn [file]
            (def env (directives-env dir file))
            (def state (string dir "/.mine/task/" id "-private/STATE.md"))
            (spit state (string (slurp state) "\n## Notes\n- owner (" O1 "): hi\n"))
            (ok (run dir "phase" id "finalize"))
            (ok (run dir "close" id))
            (def archived (string dir "/.mine/closed/task/" id "-private/STATE.md"))
            (spit archived (string (slurp archived) (string/repeat "x" 1048577)))
            (def j (json/decode (string ((ok (run-with env dir "directives" "--all" "--json")) :stdout)) true))
            (def d (first (j :directives)))
            (check (= "unknown" (d :state)) (string/format "%q" d))
            (check (string/has-prefix? "closed/ not fully read: " (d :why)) (string/format "%q" d))
            (def r (run-with env dir "apply" O1))
            (check (not= 0 (r :status)) "apply of an unknown directive")
            (check (string/find "is unknown: closed/ not fully read" (r :stderr)) (r :stderr))))))))

(test "without history, a closed document that is not read is a problem on the root, and status still answers"
  (fn []
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (ok (run dir "init"))
        (def id (new-id dir "task" "private" "--execute"))
        (def main (string (os/realpath dir)))
        (channel-home [(directive-line O1 "note" id main {"text" "hi"})]
          (fn [file]
            (def env (directives-env dir file))
            (ok (run dir "phase" id "finalize"))
            (ok (run dir "close" id))
            (big-file (string dir "/.mine/closed/task/zz-big.md") 1048577)
            (def s (ok (run-with env dir "status")))
            (check (string/find "closed/task/zz-big.md: not read: larger than 1 MiB" (s :stdout)) (s :stdout))
            (ok (run-with env dir "status" "--json"))
            (ok (run-with env dir "directives" "--all" "--json"))))))))

# ---------- backlog verbs: priority, note, release, drop

(def NOT-ACTIVE-BACKLOG "B-AAAAAAAAAAAAAAAA")

# Adds a front matter field to a document the way a person's hand edit would.
(defn add-field [file line]
  (spit file (string/replace "---\n" (string "---\n" line "\n") (slurp file))))

(test "priority sets, changes and clears a backlog item's priority and touches nothing else"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Later"))
        (def [other other-file] (new-backlog dir "Other"))
        (def before (string (slurp other-file)))
        (ok (run dir "priority" id "2"))
        # front matter holds strings only, so a number is written quoted
        (check (string/find "priority: '2'\n" (slurp file)) (slurp file))
        (ok (run dir "priority" id "10"))
        (check (string/find "priority: '10'\n" (slurp file)))
        (check (not (string/find "'2'" (slurp file))))
        (ok (run dir "priority" id "none"))
        (check (not (string/find "priority" (slurp file))) (slurp file))
        (check (string/find "# " (slurp file)))
        (check (= before (string (slurp other-file))))))))

(test "priority takes 0 and up to six digits without a leading zero, and nothing else"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Ranked"))
        (each bad ["007" "00" "1234567" "-1" "1.5" "soon" ""]
          (check (= 2 ((run dir "priority" id bad) :status)) bad))
        (check (not (string/find "priority" (slurp file))))
        (ok (run dir "priority" id "0"))
        (check (string/find "priority: '0'\n" (slurp file)))
        (ok (run dir "priority" id "123456"))))))

(test "note appends a line to a backlog item's Notes, the first one in place of the template's TODO"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Noted"))
        (def [other other-file] (new-backlog dir "Beside"))
        (def before (string (slurp other-file)))
        (ok (run dir "note" id "first" "thought"))
        (ok (run dir "note" id "second"))
        (def text (slurp file))
        (check (string/find "## Notes\n- first thought\n- second\n" text) text)
        (check (string/find "## Why" text))
        (check (= before (string (slurp other-file))))))))

(test "note adds the Notes section to an item written without one"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Old"))
        (spit file (string "---\ncreated: 2026-01-01\n---\n\n# " id " Old\n\n## Why\nneed\n"))
        (ok (run dir "note" id "late"))
        (check (= (string "---\ncreated: 2026-01-01\n---\n\n# " id " Old\n\n## Why\nneed\n\n## Notes\n- late\n")
                  (string (slurp file))) (slurp file))
        (ok (run dir "note" id "later"))
        (check (string/find "## Notes\n- late\n- later\n" (slurp file)))))))

(test "the backlog verbs refuse an item whose front matter cannot be read, and leave it as it is"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Broken"))
        (def broken "---\nneeds: [unclosed\n---\n\n# Broken\n\n## Notes\nTODO\n")
        (spit file broken)
        (each args [["priority" id "1"] ["note" id "x"] ["release" id]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string/format "%q" [args r]))
          (check (string/find "cannot be changed" (r :stderr)) (r :stderr)))
        (check (= broken (string (slurp file))))))))

(test "release lifts a unit's awaiting and a backlog item's needs, and refuses a hold that is not set"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Gated"))
        (def [other other-file] (new-backlog dir "Beside"))
        (add-field other-file "needs: owner")
        (def before (string (slurp other-file)))
        (def unit (new-id dir "task" "held" "--execute"))
        (def ufile (unit-file dir "task/held"))
        (def nothing (ok (run dir "release" id)))
        (check (string/find (string id " has no needs; nothing to release") (nothing :stdout)) (nothing :stdout))
        (add-field file "needs: owner")
        (add-field ufile "awaiting: owner")
        (ok (run dir "release" id))
        (check (not (string/find "needs" (slurp file))) (slurp file))
        (check (= before (string (slurp other-file))))
        (check (string/find "awaiting: owner" (slurp ufile)))
        (ok (run dir "note" "task/held" "next" "waiting for the owner")) # a held leaf keeps a Next
        (ok (run dir "release" "task/held"))
        (check (not (string/find "awaiting" (slurp ufile))) (slurp ufile))
        (check (string/find "phase: execute" (slurp ufile)))
        (check (string/find "waiting for the owner" (slurp ufile)) "a leaf keeps its Next")
        (def again (ok (run dir "release" unit)))
        (check (string/find "has no awaiting; nothing to release" (again :stdout)) (again :stdout))))))

(test "release clears the Next of a parent left without a hold, and its check stays clean"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "parent" "--execute"))
        (ok (run dir "note" "slice/parent" "next" "waiting for the owner"))
        (add-field (unit-file dir "slice/parent") "awaiting: owner")
        (new-id dir "task" "kid" "--parent" parent)
        (ok (run dir "release" "slice/parent"))
        (def text (slurp (unit-file dir "slice/parent")))
        (check (not (string/find "waiting for the owner" text)) text)
        (check (not (string/find "awaiting" text)) text)
        (check (not (string/find "Next" ((ok (run dir "check")) :stdout))) ((run dir "check") :stdout))))))

(test "drop deletes a backlog item and names the commit that carries it"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Stale"))
        (def [other other-file] (new-backlog dir "Kept"))
        (commit-all dir)
        (def r (ok (run dir "drop" id)))
        (check (= (string "deleted " (string/slice file (+ 1 (length dir))) " — stage it in a commit with a Work: trailer for the unit the curation is done under; dig " id " shows it again\n")
                  (r :stdout))
               (r :stdout))
        (check (not (os/stat file)))
        (check (os/stat other-file))))))

(test "drop in an out-of-band root with history deletes the item and names no trailer"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (git-in mine "init" "-q")
          (def root (string mine "/w"))
          (git-in dir "config" "dev-proc.root" root)
          (ok (run dir "init"))
          (def id (string/trim ((ok (run dir "record" "backlog" "Private" "--id")) :stdout)))
          (commit-all mine)
          (def r (ok (run dir "drop" id)))
          (check (string/has-prefix? "deleted " (r :stdout)) (r :stdout))
          (check (not (string/find "Work:" (r :stdout))) (r :stdout))
          (check (= 0 (length (os/dir (string root "/backlog"))))))))))

(test "drop moves the item to closed/ where the work dir has no git history"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (def root (string mine "/w"))
          (git-in dir "config" "dev-proc.root" root)
          (ok (run dir "init"))
          (def id (string/trim ((ok (run dir "record" "backlog" "Private" "--id")) :stdout)))
          (def r (ok (run dir "drop" id)))
          (def moved (find |(string/has-prefix? id $) (os/dir (string root "/closed/backlog"))))
          (check (= (string "moved " id " to " mine "/w/closed/backlog/" moved " — the work dir has no git history to keep it\n")
                    (r :stdout))
                 (r :stdout))
          (check (= 1 (length (filter |(string/has-prefix? id $) (os/dir (string root "/closed/backlog")))))))))))

(test "the backlog verbs exit 4 for an item or unit that is not active, and 2 for a bad argument"
  (fn []
    (with-repo
      (fn [dir]
        (def [id file] (new-backlog dir "Real"))
        (each args [["priority" NOT-ACTIVE-BACKLOG "1"] ["drop" NOT-ACTIVE-BACKLOG]
                    ["note" NOT-ACTIVE-BACKLOG "x"] ["release" NOT-ACTIVE-BACKLOG]
                    ["release" "task/none"] ["release" "U-AAAAAAAAAAAAAAAA"]]
          (def r (run dir ;args))
          (check (= 4 (r :status)) (string/format "%q" [args r])))
        (each args [["priority" id "soon"] ["priority" id] ["note" id] ["priority" "task/x" "1"]
                    ["drop" "task/x"] ["drop"] ["release"]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string/format "%q" [args r])))
        (check (not (string/find "priority" (slurp file))))))))

# ---------- apply

(def O3 "O-EEEEEEEEEEEEEEEE")

# A repo with a committed unit (in initialize, runnable to execute) and a committed backlog item. `lines-of`
# gets {:unit :backlog :main} and returns the channel's lines; `f` gets those and the channel's env.
(defn with-directives [lines-of f]
  (with-repo
    (fn [dir]
      (def unit (new-id dir "task" "work"))
      (def [backlog bfile] (new-backlog dir "Later"))
      (git-in dir "add" "-A")
      (git-in dir "commit" "-q" "-m" "work")
      (def main (string (os/realpath dir)))
      (def about {:unit unit :backlog backlog :main main})
      (channel-home (lines-of about)
        (fn [file]
          (f (merge about {:dir dir :bfile bfile :ufile (unit-file dir "task/work")
                           :env (directives-env dir file)})))))))

(defn apply-in [c & args] (run-with (c :env) (c :dir) "apply" ;args))

(defn states-in [c]
  (def j (json/decode (string ((run-with (c :env) (c :dir) "directives" "--all" "--json") :stdout)) true))
  (string/join (map |(string ($ :state)) (j :directives)) " "))

(test "apply phase writes the change and its mark in one write, stages it and prints the trailers"
  (fn []
    (with-directives
      |[(directive-line O1 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})]
      (fn [c]
        (def r (ok (apply-in c O1)))
        (def text (string (slurp (c :ufile))))
        (check (string/find "phase: execute" text) text)
        (check (string/find (string "\n- owner (" O1 "): phase initialize → execute\n") text) text)
        (check (string/find (string "\nWork: " (c :unit) "\nDirective: " O1 "\n") (r :stdout)) (r :stdout))
        (check (= "applied-uncommitted" (states-in c)) (states-in c))
        (def again (apply-in c O1))
        (check (not= 0 (again :status)))
        (check (string/find "applied, not committed" (again :stderr)) (again :stderr))
        (check (string/find (string "Directive: " O1) (again :stdout)) "the trailers are offered again")
        (git-in (c :dir) "commit" "-q" "-m" (string "move\n\nWork: " (c :unit) "\nDirective: " O1))
        (check (= "applied" (states-in c)) (states-in c))
        (check (not= 0 ((apply-in c O1) :status)))))))

(test "apply note marks a unit's on-demand Notes with the owner's text on one line, and a backlog item's Notes"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "look at\n## Notes\n  this"})
        (directive-line O2 "note" ($ :backlog) ($ :main) {"text" "later"})]
      (fn [c]
        (ok (apply-in c O1))
        (def utext (string (slurp (c :ufile))))
        (check (string/find (string "## Notes\n- owner (" O1 "): look at ## Notes this\n") utext) utext)
        (check (not (string/find "## Log" utext)) utext)
        (def r (ok (apply-in c O2)))
        (check (string/find (string "## Notes\n- owner (" O2 "): later\n") (slurp (c :bfile))) (slurp (c :bfile)))
        # a backlog item belongs to no unit, so the commit names the root of the tree
        (check (string/find (string "Work: " (c :unit) "\nDirective: " O2) (r :stdout)) (r :stdout))))))

(test "apply priority and release reuse the backlog verbs' changes and mark them"
  (fn []
    (with-directives
      |[(directive-line O1 "priority" ($ :backlog) ($ :main) {"from" nil "to" "3"})
        (directive-line O2 "release" ($ :backlog) ($ :main) {"from" "owner"})]
      (fn [c]
        (add-field (c :bfile) "needs: owner")
        (ok (apply-in c O1))
        (ok (apply-in c O2))
        (def text (string (slurp (c :bfile))))
        (check (string/find "priority: '3'\n" text) text)
        (check (not (string/find "needs: owner" text)) text)
        (check (string/find (string "- owner (" O1 "): priority none → 3\n- owner (" O2 "): needs released\n") text) text)))))

(test "apply drop with history deletes the item and stages it, the trailer being the mark"
  (fn []
    (with-directives
      |[(directive-line O1 "drop" ($ :backlog) ($ :main) {"why" "no longer wanted"})]
      (fn [c]
        (def r (ok (apply-in c O1)))
        (check (not (os/stat (c :bfile))))
        (check (string/find (string "Directive: " O1) (r :stdout)) (r :stdout))
        (check (= "applied-uncommitted" (states-in c)) (states-in c))
        (git-in (c :dir) "commit" "-q" "-m" (string "drop\n\nWork: " (c :unit) "\nDirective: " O1))
        (check (= "applied" (states-in c)) (states-in c))))))

# A work dir the repo ignores has no history: a drop marks the item, then moves it to closed/.
#
# With `shared`, the root is a folder beside the repo that every checkout of it names, as clones of one
# person's work dir do.
(defn without-history [lines-of f &opt shared]
  (with-repo
    (fn [dir]
      (def root (if shared (string dir "-oob") (string dir "/.mine")))
      (defer (when shared (sh/rm root))
        (git-in dir "config" "dev-proc.root" (if shared root ".mine"))
        (unless shared (spit (string dir "/.git/info/exclude") ".mine/\n"))
        (ok (run dir "init"))
        (def unit (new-id dir "task" "private" "--execute"))
        (def id (string/trim ((ok (run dir "record" "backlog" "Private" "--id")) :stdout)))
        (def main (string (os/realpath dir)))
        (channel-home (lines-of {:unit unit :backlog id :main main})
          (fn [file]
            (f {:dir dir :unit unit :backlog id :env (directives-env dir file)
                :bfile (string root "/backlog/" (find |(string/has-prefix? id $) (os/dir (string root "/backlog"))))})))))))

(test "without history apply writes the mark, prints no trailers, and a drop is archived"
  (fn []
    (without-history
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "hi"})
        (directive-line O2 "drop" ($ :backlog) ($ :main))]
      (fn [c]
        (def r (ok (apply-in c O1)))
        (check (not (string/find "Directive:" (r :stdout))) (r :stdout))
        (check (not (string/find "Work:" (r :stdout))) (r :stdout))
        (ok (apply-in c O2))
        (check (not (os/stat (c :bfile))))
        (check (= "applied applied" (states-in c)) (states-in c))))))

(test "a drop that crashed between its mark and its archive reads applied-unfinished, and apply finishes it"
  (fn []
    (without-history
      |[(directive-line O2 "drop" ($ :backlog) ($ :main))]
      (fn [c]
        (spit (c :bfile) (string/replace "## Notes\n" (string "## Notes\n- owner (" O2 "): dropped\n") (slurp (c :bfile))))
        (check (= "applied-unfinished" (states-in c)) (states-in c))
        (ok (apply-in c O2))
        (check (not (os/stat (c :bfile))))
        (check (= "applied" (states-in c)) (states-in c))))))

(test "apply refuses what is not pending, naming the state and why, and changes nothing"
  (fn []
    (with-directives
      |[(directive-line O1 "priority" ($ :backlog) ($ :main) {"from" "9" "to" "1"})
        (directive-line O2 "note" ($ :unit) "/elsewhere/checkout" {"text" "x"})
        (directive-line O3 "note" ($ :unit) (string user-home "/dev-proc-test-no-such-checkout") {"text" "x"})
        (directive-line "O-FFFFFFFFFFFFFFFF" "release" ($ :unit) ($ :main) {"from" "owner"})
        (directive-line "O-GGGGGGGGGGGGGGGG" "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})
        (directive-line "O-HHHHHHHHHHHHHHHH" "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "finalize"})
        (withdraw-line "O-GGGGGGGGGGGGGGGG")]
      (fn [c]
        (spit (c :ufile) (string/replace "  - done\n" "" (slurp (c :ufile)))) # no criteria: the gate is closed
        (def before (string (slurp (c :ufile))))
        (def bbefore (string (slurp (c :bfile))))
        (each [id want] [[O1 "stale"] [O2 "elsewhere"] [O3 "orphaned"] ["O-FFFFFFFFFFFFFFFF" "stale"]
                         ["O-GGGGGGGGGGGGGGGG" "withdrawn"] ["O-HHHHHHHHHHHHHHHH" "blocked"]]
          (def r (apply-in c id))
          (check (not= 0 (r :status)) id)
          (check (string/find (string id " is " want) (r :stderr)) (string id ": " (r :stderr))))
        (check (= before (string (slurp (c :ufile)))))
        (check (= bbefore (string (slurp (c :bfile)))))))))

(test "apply refuses a superseded directive and one a later directive of the same verb replaced"
  (fn []
    (with-directives
      |[(directive-line O1 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})
        (directive-line O2 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})]
      (fn [c]
        (def r (apply-in c O1))
        (check (string/find (string O1 " is superseded: replaced by " O2) (r :stderr)) (r :stderr))
        (ok (apply-in c O2))))))

(test "apply refuses in a linked worktree and an unknown directive, and needs a channel"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "x"})]
      (fn [c]
        (def wt (string (c :dir) "-wt"))
        (git-in (c :dir) "worktree" "add" "-q" "--detach" wt)
        (defer (sh/rm wt)
          (def r (run-with (c :env) wt "apply" O1))
          (check (not= 0 (r :status)))
          (check (string/find "pending (main checkout)" (r :stderr)) (r :stderr))
          (check (string/find (c :main) (r :stderr)) (r :stderr)))
        (check (= 4 ((apply-in c O2) :status)))
        (check (= 2 ((apply-in c "nonsense") :status)))
        (def none (run (c :dir) "apply" O1))
        (check (not= 0 (none :status)))
        (check (string/find "dev-proc.directives" (none :stderr)) (none :stderr))))))

(test "a backlog item's commit is made under the highest unit, a project before a parentless task"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :backlog) ($ :main) {"text" "x"})]
      (fn [c]
        (def project (new-id (c :dir) "project" "big"))
        (def r (ok (apply-in c O1)))
        (check (string/find (string "Work: " project "\n") (r :stdout)) (r :stdout))
        (check (not (string/find "equally high" (r :stderr))) (r :stderr))))))

(test "apply warns when several units are equally the highest to name a backlog item's commit under"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :backlog) ($ :main) {"text" "x"})]
      (fn [c]
        (new-id (c :dir) "project" "big")
        (new-id (c :dir) "project" "also")
        (def r (ok (apply-in c O1)))
        (check (string/find "2 units are equally high (project/also, project/big)" (r :stderr)) (r :stderr))))))

(test "apply of a backlog item's directive with no active unit says no Work: line is asked for"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :backlog) ($ :main) {"text" "x"})]
      (fn [c]
        (sh/rm (string/slice (c :ufile) 0 (- (length (c :ufile)) (length "/STATE.md"))))
        (def r (ok (apply-in c O1)))
        (check (string/find "no active unit: check-msg asks for no Work: line here" (r :stderr)) (r :stderr))
        (check (not (string/find "Work:" (r :stdout))) (r :stdout))))))

(test "apply of a drop refuses an item never committed, keeping it, and takes it once committed"
  (fn []
    (with-repo
      (fn [dir]
        (new-id dir "task" "work")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "work")
        (def [id file] (new-backlog dir "Fresh"))
        (channel-home [(directive-line O1 "drop" id (string (os/realpath dir)) {})]
          (fn [channel]
            (def c {:dir dir :env (directives-env dir channel)})
            (def r (apply-in c O1))
            (check (not= 0 (r :status)))
            (check (string/find (string "cannot remove " id ": its history does not hold these as they are on disk:") (r :stderr)) (r :stderr))
            (check (string/find "(not in HEAD)" (r :stderr)) (r :stderr))
            (check (os/stat file) "the item is kept")
            (git-in dir "add" "-A")
            (git-in dir "commit" "-q" "-m" "item")
            (ok (apply-in c O1))
            (check (not (os/stat file)))))))))

(test "apply of a drop refuses an item changed since its commit, such as by a priority applied and not committed"
  (fn []
    (with-directives
      |[(directive-line O1 "priority" ($ :backlog) ($ :main) {"from" nil "to" "3"})
        (directive-line O2 "drop" ($ :backlog) ($ :main) {})]
      (fn [c]
        (ok (apply-in c O1))
        (def r (apply-in c O2))
        (check (not= 0 (r :status)))
        (check (string/find (string "cannot remove " (c :backlog) ":") (r :stderr)) (r :stderr))
        (check (string/find "(changed since HEAD)" (r :stderr)) (r :stderr))
        (check (string/find "priority: '3'" (slurp (c :bfile))) "the staged change is kept")
        (git-in (c :dir) "commit" "-q" "-m" (string "prio\n\nWork: " (c :unit) "\nDirective: " O1))
        (ok (apply-in c O2))
        (check (not (os/stat (c :bfile))))))))

(test "apply finishes nothing outside the main work tree, an applied-unfinished drop included"
  (fn []
    (without-history
      |[(directive-line O2 "drop" ($ :backlog) ($ :main))]
      (fn [c]
        (spit (c :bfile) (string/replace "## Notes\n" (string "## Notes\n- owner (" O2 "): dropped\n") (slurp (c :bfile))))
        (def wt (string (c :dir) "-wt"))
        (git-in (c :dir) "commit" "-q" "--allow-empty" "-m" "start")
        (git-in (c :dir) "worktree" "add" "-q" "--detach" wt)
        (defer (sh/rm wt)
          (def r (run-with (c :env) wt "apply" O2))
          (check (not= 0 (r :status)))
          (check (string/find (string O2 " is applied, not finished: finish it in the main work tree, " (os/realpath (c :dir))) (r :stderr)) (r :stderr))
          (check (os/stat (c :bfile)) "the item stays where it was"))
        (ok (apply-in c O2))
        (check (not (os/stat (c :bfile)))))
      true)))

(test "phase --force requires --reason and records it per root kind (team, no-history)"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "task" "page"))
        (def file (unit-file dir "task/page"))
        (ok (run dir "phase" id "execute"))
        (check (string/find "phase: execute\n" (slurp file)) (slurp file))
        (check (not (string/find "## Log" (slurp file))) (slurp file))
        (check (not (string/find "## Notes" (slurp file))) (slurp file))
        # --reason without --force is refused
        (def stray-reason (run dir "phase" id "finalize" "--reason" "not forced"))
        (check (= 2 (stray-reason :status)) (string/format "%q" stray-reason))
        (check (string/find "--reason is only for --force" (stray-reason :stderr)) (stray-reason :stderr))
        (spit file (string/replace "  - done\n" "" (slurp file)))
        (def blocked (run dir "phase" id "finalize"))
        (check (not= 0 (blocked :status)))
        (check (string/find "--force --reason" (blocked :stderr)) (blocked :stderr))
        # --force without --reason, or with blank --reason, is refused without changing STATE.md
        (each bad [["phase" id "finalize" "--force"]
                   ["phase" id "finalize" "--force" "--reason" ""]
                   ["phase" id "finalize" "--force" "--reason" "   \n\t  "]]
          (def r (run dir ;bad))
          (check (= 2 (r :status)) (string/format "%q -> %q" bad r))
          (check (string/find "--force requires --reason" (r :stderr)) (r :stderr))
          (check (string/find "phase: execute\n" (slurp file)) "STATE.md changed on refused --force"))
        # Team root prints the reason line to put in the commit message and stays out of STATE.md
        (def forced (ok (run dir "phase" id "finalize" "--force" "--reason" "owner approved early wrap-up")))
        (check (string/find "(forced — include in the commit message:)\n  Force reason: owner approved early wrap-up"
                            (forced :stdout))
               (forced :stdout))
        (check (not (string/find "## Notes" (slurp file))) "with git history, forced override stays out of STATE.md")
        (def again (ok (run dir "phase" id "finalize")))
        (check (string/find "already in finalize" (again :stdout)) (again :stdout))))
    # Without git history, a forced override records the reason in on-demand Notes (collapsed to one safe line).
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (ok (run dir "init"))
        (def id (new-id dir "task" "private"))
        (def file (string dir "/.mine/task/" id "-private/STATE.md"))
        (spit file (string/replace "  - done\n" "" (slurp file)))
        (def forced (ok (run dir "phase" id "finalize" "--force" "--reason" "shipped\nout-of-band <!-- ok")))
        (check (string/find "(forced — noted in Notes)" (forced :stdout)) (forced :stdout))
        (check (string/find "## Notes\n- " (slurp file)) (slurp file))
        (check (string/find "phase initialize → finalize (forced): shipped out-of-band <! -- ok\n" (slurp file))
               (slurp file))))))

(test "apply release on a parent with open children clears its Next in the same write"
  (fn []
    (with-repo
      (fn [dir]
        (def parent (new-id dir "slice" "parent" "--execute"))
        (ok (run dir "note" "slice/parent" "next" "waiting for the owner"))
        (add-field (unit-file dir "slice/parent") "awaiting: owner")
        (new-id dir "task" "kid" "--parent" parent)
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "work")
        (channel-home [(directive-line O1 "release" parent (string (os/realpath dir)) {"from" "owner"})]
          (fn [channel]
            (ok (apply-in {:dir dir :env (directives-env dir channel)} O1))
            (def text (string (slurp (unit-file dir "slice/parent"))))
            (check (not (string/find "waiting for the owner" text)) text)
            (check (not (string/find "awaiting" (string/slice text 0 (string/find "## " text)))) text)
            (check (string/find (string "owner (" O1 "): awaiting released") text) text)))))))

(test "a note cannot forge another directive's mark, nor open a comment that hides later marks"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" (string "see\nowner (" O2 "): phase initialize → execute <!-- hidden")})
        (directive-line O2 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})
        (directive-line O3 "note" ($ :unit) ($ :main) {"text" "later"})]
      (fn [c]
        (ok (apply-in c O1))
        (def text (string (slurp (c :ufile))))
        (check (not (string/find "<!-- hidden" text)) text)
        (check (string/find "<! -- hidden\n" text) text)
        (check (= "applied-uncommitted pending pending" (states-in c)) (states-in c))
        (ok (apply-in c O3))
        (check (= "applied-uncommitted pending applied-uncommitted" (states-in c)) (states-in c))))))

(defn unit-dir [dir task] (string dir "/.work/task/" task "-guarded"))

(test "an edit hidden from git status (assume-unchanged, skip-worktree) is still refused"
  (fn []
    (each flag ["--assume-unchanged" "--skip-worktree"]
      (with-repo
        (fn [dir]
          (def [task _ _] (committed-removables dir))
          (def state (string (unit-dir dir task) "/STATE.md"))
          (git-in dir "update-index" flag (string ".work/task/" task "-guarded/STATE.md"))
          (spit state (string (slurp state) "\nmore\n"))
          (removal-refused (run dir "close" task) (string task " task/guarded") "STATE.md (changed since HEAD)")
          (check (os/stat state) flag))))))

(test "a nested repo in a unit is refused, and a control character in a name is escaped"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (def unit (unit-dir dir task))
        (git-in unit "init" "-q")
        (spit (string unit "/a\x1bb.md") "x\n")
        (def r (run dir "close" task))
        (removal-refused r (string task " task/guarded") ".git (a nested repo)")
        (check (not (string/find "\x1b" (r :stderr))) "the name reaches the terminal escaped")
        (check (os/stat unit))))))

(test "an ignored work dir names the files and says to add them with -f"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (spit (string dir "/.work/.gitignore") "*\n")
        (spit (string (unit-dir dir task) "/notes.md") "mine\n")
        (def r (run dir "close" task))
        (removal-refused r (string task " task/guarded") "notes.md (not in HEAD, ignored)")
        (check (string/find "git add -f" (r :stderr)) (r :stderr))))))

(test "a unit with no commit at all (unborn HEAD) cannot be removed"
  (fn []
    (with-repo
      (fn [dir]
        (def task (new-id dir "task" "guarded" "--execute"))
        (ok (run dir "phase" task "finalize"))
        (def r (run dir "close" task))
        (check (not= 0 (r :status)))
        (check (string/find "STATE.md (not in HEAD)" (r :stderr)) (r :stderr))
        (check (os/stat (unit-dir dir task)))))))

(test "record --supersedes with several olds, one dirty, writes and removes nothing"
  (fn []
    (with-repo
      (fn [dir]
        (def a (record-decision dir "First"))
        (def b (record-decision dir "Second"))
        (commit-all dir)
        (def decisions (string dir "/.work/decisions"))
        (def b-file (string decisions "/" (find |(string/has-prefix? b $) (os/dir decisions))))
        (spit b-file (string (slurp b-file) "\nedited\n"))
        (def before (os/dir decisions))
        (def r (run dir "record" "decision" "Third" "--read-if" "x" "--supersedes" (string a "," b)))
        (removal-refused r (string a ", " b) "(changed since HEAD)")
        (check (deep= before (os/dir decisions)))))))

(test "a work dir reached through a symlink is guarded and closes like any other"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (def links (tmp-dir))
        (defer (do (sh/rm mine) (sh/rm links))
          (git-in mine "init" "-q")
          (os/symlink mine (string links "/mine"))
          (git-in dir "config" "dev-proc.root" (string links "/mine/w"))
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (removal-refused (run dir "close" task) (string task " task/private") "(not in HEAD)")
          (commit-all mine)
          (ok (run dir "close" task))
          (check (not (os/stat (string mine "/w/task/" task "-private"))))
          (check (no-closed? mine)))))))

(test "a refused repo is found through a symlinked root"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (def links (tmp-dir))
        (def outside (tmp-dir))
        (defer (do (sh/rm mine) (sh/rm links) (sh/rm outside))
          (git-in mine "init" "-q")
          (os/symlink mine (string links "/mine"))
          (def root (string links "/mine/w"))
          (ok (run dir "init" "--root" root))
          (def task (new-id dir "task" "guarded" "--execute" "--root" root))
          (ok (run dir "phase" task "finalize" "--root" root))
          (commit-all mine)
          (def r (run-with REFUSING-ENV outside "close" task "--root" root))
          (check (not= 0 (r :status)))
          (check (string/find "git refuses the repo at " (r :stderr)) (r :stderr))
          (check (os/stat (string mine "/w/task/" task "-guarded/STATE.md"))))))))

(test "an ancestor .git that git does not discover is no history, not a refusal"
  (fn []
    (def parent (tmp-dir))
    (defer (sh/rm parent)
      (git-in parent "init" "-q")
      (def child (string parent "/child"))
      (os/mkdir child)
      (def env {:env (merge (PLAIN-ENV :env) {"GIT_CEILING_DIRECTORIES" parent})})
      (ok (run-with env child "init"))
      (def task (string/trim ((ok (run-with env child "new" "task" "guarded" "--execute" "--id" "--owner" "BR" "--criterion" "done")) :stdout)))
      (ok (run-with env child "phase" task "finalize"))
      (ok (run-with env child "close" task))
      (check (os/stat (string child "/.work/closed/task")) "kept in closed/"))))

(test "a .git that cannot be entered counts as a repo git refuses"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (do (os/chmod (string mine "/.git") 8r755) (sh/rm mine))
          (git-in mine "init" "-q")
          (git-in dir "config" "dev-proc.root" (string mine "/w"))
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (os/chmod (string mine "/.git") 0)
          (def r (run dir "close" task))
          (check (not= 0 (r :status)))
          (check (string/find "git refuses the repo at " (r :stderr)) (r :stderr)))))))

(test "dig shows a closed/ copy that is too large as not shown"
  (fn []
    (def dir (tmp-dir))
    (defer (sh/rm dir)
      (ok (run dir "init"))
      (def task (new-id dir "task" "guarded" "--execute"))
      (ok (run dir "phase" task "finalize"))
      (ok (run dir "close" task))
      (def state (string dir "/.work/closed/task/" task "-guarded/STATE.md"))
      (spit state (string/repeat "x" (+ 1 (* 1024 1024))))
      (def d (ok (run dir "dig" task)))
      (check (string/find "(not shown: " (d :stdout)) (d :stdout)))))

(test "a surrounding hook's GIT_DIR and GIT_INDEX_FILE do not change which repo is asked"
  (fn []
    (with-repo
      (fn [dir]
        (def mine (tmp-dir))
        (defer (sh/rm mine)
          (git-in mine "init" "-q")
          (git-in dir "config" "dev-proc.root" (string mine "/w"))
          (ok (run dir "init"))
          (def [task _] (close-and-supersede dir))
          (commit-all mine)
          (def env {:env (merge (PLAIN-ENV :env) {"GIT_DIR" (string dir "/.git") "GIT_INDEX_FILE" (string dir "/.git/index")})})
          (ok (run-with env dir "close" task))
          (check (no-closed? mine)))))))

(defn unit-state [dir task] (string (unit-dir dir task) "/STATE.md"))

(test "a committed unit closes under eol and clean-filter attributes, and an edit still refuses"
  (fn []
    (each [attributes setup crlf?]
          [["* text eol=crlf\n" (fn [_] nil) true]
           ["*.md filter=up\n" (fn [d] (git-in d "config" "filter.up.clean" "tr a-z A-Z") (git-in d "config" "filter.up.smudge" "cat")) false]]
      (with-repo
        (fn [dir]
          (spit (string dir "/.gitattributes") attributes)
          (setup dir)
          (def [task _ _] (committed-removables dir))
          (def committed (slurp (unit-state dir task)))
          # What a checkout under the attribute would leave on disk.
          (def on-disk (if crlf? (string/replace-all "\n" "\r\n" committed) committed))
          (spit (unit-state dir task) (string on-disk "more\n"))
          (removal-refused (run dir "close" task) (string task " task/guarded") "STATE.md (changed since HEAD)")
          (spit (unit-state dir task) on-disk)
          (ok (run dir "close" task))
          (check (not (os/stat (unit-dir dir task)))))))))

(test "a safe.directory in the person's GIT_CONFIG_COUNT config still holds"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (def env {:env (merge (REFUSING-ENV :env) {"GIT_CONFIG_COUNT" "1" "GIT_CONFIG_KEY_0" "safe.directory"
                                                    "GIT_CONFIG_VALUE_0" (os/realpath dir)})})
        (ok (run-with env dir "close" task))
        (check (not (os/stat (unit-dir dir task))))))))

(test "the safe.directory line is quoted for a path with a single quote and left out for a control character"
  (fn []
    (def parent (tmp-dir))
    (defer (sh/rm parent)
      (def quoted (string parent "/it's"))
      (os/mkdir quoted)
      (git-in quoted "init" "-q")
      (ok (run quoted "init"))
      (check-refused quoted REFUSING-ENV (string "'" (string/replace-all "'" "'\\''" (os/realpath quoted)) "'"))
      (def odd (string parent "/a\nb"))
      (os/mkdir odd)
      (git-in odd "init" "-q")
      (ok (run odd "init"))
      (check-refused odd REFUSING-ENV nil))))

(test "with no git on PATH nothing crashes and nothing is removed"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (def env {:env {"PATH" "/nonexistent" "HOME" (os/getenv "HOME")}})
        (each args [["status"] ["close" task]]
          (def r (run-with env dir ;args))
          (check (not (string/find "traceback" (string (r :stderr) (r :stdout)))) (r :stderr)))
        (check (os/stat (unit-state dir task)))))))

(test "an entry below the unit that cannot be read is named, not taken for gone"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (def sub (string (unit-dir dir task) "/sub"))
        (os/mkdir sub)
        (spit (string sub "/f.md") "x\n")
        (commit-all dir)
        (os/chmod sub 8r444)
        (defer (os/chmod sub 8r755)
          (def r (run dir "close" task))
          (removal-refused r (string task " task/guarded") "f.md (cannot be read)")
          (check (os/stat (unit-state dir task))))))))

(test "what no commit can hold gets no commit-first advice, and a submodule gitlink is refused"
  (fn []
    (with-repo
      (fn [dir]
        (def [task _ _] (committed-removables dir))
        (def unit (unit-dir dir task))
        (check (= 0 (os/execute ["mkfifo" (string unit "/pipe")] :p)))
        (def r (run dir "close" task))
        (removal-refused r (string task " task/guarded") "pipe (a fifo")
        (check (not (string/find "commit them first" (r :stderr))) (r :stderr))
        (check (string/find "move or remove them" (r :stderr)) (r :stderr))
        (os/rm (string unit "/pipe"))
        (def inner (string unit "/inner"))
        (os/mkdir inner)
        (git-in inner "init" "-q")
        (spit (string inner "/x.md") "x\n")
        (commit-all inner)
        (commit-all dir)
        (removal-refused (run dir "close" task) (string task " task/guarded") "inner/.git (a nested repo)")
        (check (os/stat (unit-state dir task)))))))

# ---------- completion

(test "every command has a one-line summary, and every kind the tables name is one completion answers"
  (fn []
    (def known [:path :note-section ;(keys dp/ID-KINDS)])
    (defn kind? [kind]
      (or (nil? kind) (and (indexed? kind) (all string? kind)) (truthy? (index-of kind known))))
    (eachp [name command] dp/COMMANDS
      (def summary (command :summary))
      (check (and (string? summary) (not (empty? summary)) (not (string/find "\n" summary))) (string name ": no summary"))
      (check (indexed? (command :args)) (string name ": no :args"))
      (each kind (command :args) (check (kind? kind) (string name ": unknown kind " (string/format "%q" kind))))
      (eachp [flag kind] (or (command :flag-kinds) {})
        (check (index-of flag (command :flags)) (string name ": --" flag " is not one of its flags"))
        (check (kind? kind) (string name ": --" flag " has an unknown kind"))))
    (eachp [name flag] dp/FLAGS
      (check (index-of (flag :arity) [:boolean :value :repeatable]) (string "--" name ": no arity"))
      (check (kind? (flag :kind)) (string "--" name ": unknown kind"))
      (check (or (not= :boolean (flag :arity)) (nil? (flag :kind))) (string "--" name " takes no value")))))

(defn same-set [want got &opt what]
  (check (deep= (sort (array ;want)) (sort (array ;got))) (string what ": wanted " (string/format "%q" want) ", got " (string/format "%q" got))))

# The help is written by hand, so the tables it repeats are held to it: each command's usage lines (its
# first line cut where the description starts, the lines that continue it, and for [body] the line
# that says what it is) name exactly the command's flags, and as many positionals as its :args, a
# choice among values naming them all. --hook is the hooks' own and no person's usage.
(test "each command's usage in the help agrees with its table"
  (fn []
    (def lines (string/split "\n" dp/HELP))
    (def flags-in (peg/compile ~(any (+ (* "--" (<- (some (+ (range "az") "-")))) 1))))
    (eachp [name command] dp/COMMANDS
      (def at (find-index |(string/has-prefix? (string "  " name " ") $) lines))
      (check at (string name ": no usage line in the help"))
      (def start (lines at))
      (def gap (last (string/find-all "   " start)))
      (def head (if gap (string/slice start 0 gap) start))
      (def more (take-while |(string/has-prefix? "      [" $) (slice lines (+ at 1))))
      (def usage (string/join [head ;more ;(if (string/find "[body]" (string/join [head ;more])) (filter |(string/has-prefix? "  [body] =" $) lines) [])] "\n"))
      (def want (filter |(not= $ "hook") (command :flags)))
      (same-set want (peg/match flags-in usage) (string name ": flags in its usage"))
      (def tokens (take-while |(not (string/has-prefix? "[--" $)) (slice (filter |(not (empty? $)) (string/split " " head)) 1)))
      (check (>= (length tokens) (length (command :args))) (string name ": usage has " (length tokens) " positionals, :args " (length (command :args))))
      (eachp [i kind] (command :args)
        (when (and (indexed? kind) (string/find "|" (tokens i)))
          (each choice kind (check (string/find choice (tokens i)) (string name ": usage does not offer " choice))))))))

(defn completed
  "What `--complete <words>` prints in `dir`: {:status :values :lines}, a value being what comes before the tab."
  [opts dir & words]
  (def r (run-with opts dir "--complete" ;words))
  (check (= "" (r :stderr)) (string "stderr: " (r :stderr)))
  (def lines (filter |(not (empty? $)) (string/split "\n" (r :stdout))))
  {:status (r :status) :lines lines :values (map |(first (string/split "\t" $)) lines)})

(defn values-of [dir & words]
  (def c (completed {} dir ;words))
  (check (= 0 (c :status)) (string "--complete " (string/join words " ") " exited " (c :status)))
  (c :values))

(test "completion names the commands, filtered by prefix and each with its summary; --complete is not one"
  (fn []
    (with-repo
      (fn [dir]
        (def all (completed {} dir ""))
        (check (= 0 (all :status)))
        (same-set (keys dp/COMMANDS) (all :values) "commands")
        (each line (all :lines) (check (string/find "\t" line) line))
        (check (find |(= $ (string "status\t" ((dp/COMMANDS "status") :summary))) (all :lines)))
        (same-set ["status"] (values-of dir "sta") "prefix")
        (same-set [] (values-of dir "bogus") "no such command")))))

(test "completion offers a command's flags once, and the flags every command takes"
  (fn []
    (with-repo
      (fn [dir]
        (same-set ["--json" "--detail" "--help" "--directives" "--root"] (values-of dir "status" "--") "flags")
        (same-set ["--json"] (values-of dir "status" "--j") "flag prefix")
        (same-set ["--json"] (values-of dir "status" "-" "--j") "an option is no prefix of a value")
        (same-set ["--detail" "--help" "--directives" "--root"] (values-of dir "status" "--json" "--") "a boolean given is not offered again")
        (same-set ["--help" "--directives" "--root"] (values-of dir "status" "--json" "--detail" "--") "nor are two")
        (same-set ["--owner"] (values-of dir "new" "task" "x" "--owner" "BR" "--ow") "a repeatable is")
        (same-set [] (values-of dir "find" "--" "--") "after -- there are no flags")
        (same-set [] (values-of dir "status" "--bogus=") "an unknown flag has no values")))))

(test "completion names a flag's value by its kind, as one word or two"
  (fn []
    (with-repo
      (fn [dir]
        (same-set dp/TYPES (values-of dir "rescope" "x" "--type" "") "--type")
        (same-set ["--type=task"] (values-of dir "rescope" "x" "--type=ta") "--type=")
        (same-set dp/TYPES (values-of dir "new" "") "new's first word")
        (same-set ["structural" "cornerstone"] (values-of dir "record" "decision" "T" "--importance" "") "--importance")
        (same-set ["--with=plan"] (values-of dir "new" "task" "x" "--with=p") "--with=")
        (same-set dp/TYPES (values-of dir "new" "--owner" "BR" "") "a flag's value is no positional")
        (same-set dp/TYPES (values-of dir "new" "--" "") "after --")
        (same-set ["none"] (values-of dir "rescope" "x" "--parent" "no") "rescope clears a parent with none")
        (same-set [] (values-of dir "new" "task" "x" "--parent" "no") "new has none to give")
        (def old (values-of dir "record" "decision" "T" "--supersedes" ""))
        (check (and (not (empty? old)) (all |(string/has-prefix? "D-" $) old)) "--supersedes names decisions")))))

(test "completion names units, records and directives of the work dir, the ids once a prefix asks for them"
  (fn []
    (with-directives
      |[(directive-line O1 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})
        (directive-line O2 "note" ($ :unit) ($ :main) {"text" "a"})
        (withdraw-line O2)
        (directive-line "O-DDDDDDDDDDDDDDDD" "note" "U-EEEEEEEEEEEEEEEE" ($ :main) {"text" "gone"})]
      (fn [c]
        (def dir (c :dir))
        (def env (c :env))
        (defn in-env [& words] ((completed env dir ;words) :values))
        (def decision (first (filter |(string/has-prefix? "D-" $) (in-env "importance" ""))))
        (check decision "a decision is offered")
        (same-set ["task/work"] (in-env "phase" "") "labels")
        (same-set [(c :unit)] (in-env "phase" "U") "unit ids")
        (check (find |(string/has-prefix? (string (c :unit) "\ttask/work") $) ((completed env dir "phase" "U") :lines)) "an id says its label")
        (check (find |(string/has-suffix? "\tinitialize" $) ((completed env dir "phase" "") :lines)) "a label says its phase")
        (same-set ["task/work"] (in-env "note" "") "note's first word: a unit, or once asked a backlog item")
        (same-set [(c :backlog)] (in-env "note" "B") "backlog ids")
        (same-set ["next" "evidence" "harvest"] (in-env "note" "task/work" "") "sections")
        (same-set [] (in-env "note" (c :backlog) "") "a backlog note takes text")
        (same-set [(c :backlog)] (in-env "drop" "") "drop")
        (same-set ["none"] (in-env "priority" (c :backlog) "") "priority")
        (same-set ["cornerstone" "structural" "none"] (in-env "importance" decision "") "importance")
        (same-set dp/PHASES (in-env "phase" "task/work" "") "phases")
        (same-set ["execute"] (in-env "phase" "task/work" "ex") "phase prefix")
        (same-set dp/RECORD-KINDS (in-env "record" "") "record kinds")
        (same-set ["install"] (in-env "hooks" "") "hooks")
        (same-set ["task/work"] (in-env "save" "t") "save")
        (same-set ["task/work"] (in-env "save" "task/work" "t") "save repeats its kind")
        (same-set [(c :unit)] (in-env "status" "U") "status")
        (same-set [(c :backlog)] (in-env "new" "task" "x" "--from" "B") "--from")
        (check (find |(string/find "Later" $) ((completed env dir "drop" "") :lines)) "an item says its title")
        (check (find |(string/find "Shaders come from Slang" $) ((completed env dir "importance" "") :lines)) "a decision says its title")
        (def dig (in-env "dig" ""))
        (check (and (index-of (c :unit) dig) (index-of (c :backlog) dig) (index-of decision dig) (index-of O1 dig)) (string/format "%q" dig))
        (same-set [O1] (in-env "apply" "") "only a directive that can still be applied")
        (check (find |(string/find "phase" $) ((completed env dir "apply" "") :lines)) "a directive says what it asks")
        (same-set [O1] ((completed (c :env) dir "apply" "--directives" (get-in c [:env :env "DEV_PROC_DIRECTIVES"]) "") :values) "--directives")
        (ok (apply-in c O1))
        (same-set [] (in-env "apply" "") "an applied one is gone")))))

(test "completion honours --root, --directives and their environment, and a broken one gives nothing"
  (fn []
    (with-repo
      (fn [dir]
        (def other (string dir "/other"))
        (ok (run dir "init" other))
        (ok (run dir "new" "task" "elsewhere" "--root" other "--owner" "BR" "--criterion" "done"))
        (same-set ["task/elsewhere"] (values-of dir "phase" "--root" other "") "--root")
        (same-set ["task/elsewhere"] (values-of dir "phase" (string "--root=" other) "") "--root=")
        (def env {:env {"PATH" (os/getenv "PATH") "HOME" (os/getenv "HOME") "GIT_CONFIG_GLOBAL" "/dev/null"
                        "GIT_CONFIG_NOSYSTEM" "1" "DEV_PROC_ROOT" other}})
        (same-set ["task/elsewhere"] ((completed env dir "phase" "") :values) "DEV_PROC_ROOT")
        (same-set [] (values-of dir "phase" "--root" (string dir "/nonexistent") "") "a root that is not there")
        (same-set [] ((completed {:env (merge-into @{} (env :env) {"DEV_PROC_ROOT" "relative"})} dir "phase" "") :values)
                  "a root that is not absolute")
        (def bare (tmp-dir))
        (defer (sh/rm bare)
          (def c (completed {} bare "phase" ""))
          (check (= 0 (c :status)) "no work dir is not a failure")
          (check (empty? (c :values))))))))

(test "completion leaves paths to the shell, and changes nothing"
  (fn []
    (with-repo
      (fn [dir]
        (def before (string ((ok (run dir "status")) :stdout) (os/stat (string dir "/.work") :modified)))
        (each words [["init" ""] ["status" "--root" ""] ["status" "--root="] ["new" "--body-file" "x"]
                     ["check-msg" ""] ["record" "decision" "T" "--ref=sk"]]
          (def c (completed {} dir ;words))
          (check (= 10 (c :status)) (string (string/join words " ") " exited " (c :status)))
          (check (empty? (c :lines))))
        (each words [["phase" ""] ["dig" ""] ["status" "--"] ["note" "x" ""]]
          (completed {} dir ;words))
        (check (not (os/stat (string dir "/.git/dev-proc.lock"))) "no lock is taken")
        (check (= before (string ((ok (run dir "status")) :stdout) (os/stat (string dir "/.work") :modified)))
               "nothing is written")))))

# The shells answer through the repo's own dp, found first on a PATH of its own.
(def repo-top (let [parts (string/split "/" cli)] (string/join (slice parts 0 -5) "/")))

(defn in-shell
  "Runs `argv` in `dir` with the repo's dp on the PATH and a home of its own, so the person's shell
  settings and XDG dirs are never read or written; returns {:status :lines :err}."
  [dir bin argv]
  (def home (tmp-dir))
  (defer (sh/rm home)
    (def p (os/spawn argv :pe {:cd dir :out :pipe :err :pipe
                               "PATH" (string bin ":" (os/getenv "PATH")) "HOME" home
                               "XDG_CONFIG_HOME" (string home "/config") "XDG_DATA_HOME" (string home "/data")
                               "XDG_CACHE_HOME" (string home "/cache") "XDG_STATE_HOME" (string home "/state")
                               "GIT_CONFIG_GLOBAL" "/dev/null" "GIT_CONFIG_NOSYSTEM" "1"}))
    (def [o e] (ev/with-deadline 60 (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all))))
    {:status (os/proc-wait p) :lines (filter |(not (empty? $)) (string/split "\n" (string o))) :err (string e)}))

(defn shell-ready? [command] (= 0 (os/execute ["sh" "-c" (string command " >/dev/null 2>&1")] :p)))

(defn with-dp-on-path [f]
  (def bin (tmp-dir))
  (defer (sh/rm bin)
    (each name ["dp" "dev-proc"] (os/symlink (string repo-top "/tools/dp") (string bin "/" name)))
    (f bin)))

# What each shell is asked, as the words of the line with the one under the cursor last, and what
# dp's shim must answer. The cases that name earlier words (the unit before the phase, the flag
# already given) hold the shim to passing the whole line on, not only the word under the cursor.
(def SHELL-CASES
  [[["dp" ""] (keys dp/COMMANDS) "every command"]
   [["dp" "ph"] ["phase"] "a prefix"]
   [["dp" "status" "--"] ["--json" "--detail" "--help" "--directives" "--root"] "flags"]
   [["dp" "status" "--json" "--"] ["--detail" "--help" "--directives" "--root"] "a flag already given is not offered"]
   [["dp" "phase" "task/w"] ["task/work"] "a label"]
   [["dp" "phase" "task/work" ""] dp/PHASES "the phase of the unit before it"]
   [["dp" "note" "task/work" "e"] ["evidence"] "a section of the unit before it"]
   [["dp" "bogus" ""] [] "no such command"]
   [["dev-proc" "phase" "task/w"] ["task/work"] "the long name"]])

(test "fish completes dp from the whole line, with a description, and offers paths"
  (fn []
    (cond
      (not (and (os/stat (string repo-top "/tools/dp")) (os/stat (string repo-top "/completions/dp.fish"))))
      (print "skipped: no repo dp/completions")
      (not (shell-ready? "command -v fish"))
      (print "skipped: no fish")
      (with-repo
        (fn [dir]
          (new-id dir "task" "work")
          (with-dp-on-path
            (fn [bin]
              (defn fish-lines [line]
                (def r (in-shell dir bin ["fish" "--no-config" "-c" (string "source " repo-top "/completions/" (first (string/split " " line)) ".fish; complete -C '" line "'")]))
                (check (= 0 (r :status)) (r :err))
                (check (= "" (r :err)) (string "fish said: " (r :err)))
                (r :lines))
              (defn fish [line] (map |(first (string/split "\t" $)) (fish-lines line)))
              (each [words want what] SHELL-CASES
                (same-set want (fish (string/join words " ")) what))
              (check (find |(string/find "\t" $) (fish-lines "dp ph")) "a description")
              (same-set ["--with=plan"] (fish "dp new task x --with=p") "--flag=value")
              (same-set [(string dir "/.work/")] (fish (string "dp status --root " dir "/.wo")) "a path"))))))))

(test "bash completes dp from the whole line, and a --flag=value as bash words it"
  (fn []
    (cond
      (not (and (os/stat (string repo-top "/tools/dp")) (os/stat (string repo-top "/completions/dp.bash"))))
      (print "skipped: no repo dp/completions")
      (not (shell-ready? "bash -c 'source /usr/share/bash-completion/bash_completion && declare -F _comp_initialize'"))
      (print "skipped: no bash-completion with _comp_initialize")
      (with-repo
        (fn [dir]
          (new-id dir "task" "work")
          (with-dp-on-path
            (fn [bin]
              # bash breaks the line at every = too, so --with=p reaches the function as --with = p
              (def break-at-equals (peg/compile ~(any (+ (<- "=") (<- (some (if-not "=" 1)))))))
              (defn bash [& words]
                (def name (first words))
                (def broken (mapcat |(if (empty? $) [""] (peg/match break-at-equals $)) words))
                # compopt is refused outside a completion bash is itself running, which this is not
                (def script (string "source /usr/share/bash-completion/bash_completion\nsource " repo-top "/completions/" name ".bash\ncompopt() { :; }\n"
                                    "COMP_WORDS=(" (string/join (map |(string "'" $ "'") broken) " ") ")\n"
                                    "COMP_CWORD=$((${#COMP_WORDS[@]} - 1))\nCOMP_LINE='" (string/join words " ") "'\nCOMP_POINT=${#COMP_LINE}\n"
                                    "_" (string/replace-all "-" "_" name) " " name " \"${COMP_WORDS[COMP_CWORD]}\" \"${COMP_WORDS[COMP_CWORD-1]}\"\n"
                                    "printf '%s\\n' \"${COMPREPLY[@]}\"\n"))
                (def r (in-shell dir bin ["bash" "--noprofile" "--norc" "-c" script]))
                (check (= 0 (r :status)) (r :err))
                (check (= "" (r :err)) (string "bash said: " (r :err)))
                (r :lines))
              (each [words want what] SHELL-CASES
                (same-set want (bash ;words) what))
              # the candidate replaces what follows the last =, so it is the value alone
              (same-set ["plan"] (bash "dp" "new" "task" "x" "--with=p") "--flag=value")
              (same-set ["task/work"] (bash "dp" "rescope" "--parent=task/w") "--flag=value, a label")
              (same-set [] (bash "dp" "status" "--root" (string dir "/.wo")) "a path is bash's own to complete"))))))))

# ---------- Slice 1: no-log invariants, directive dual-read, staged blob checks, team-only roots

(test "legacy ## Log is preserved, dual-read for directives across views/dig/trailers, and produces no check warning"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "from before"})
        (directive-line O2 "note" ($ :unit) ($ :main) {"text" "from now"})]
      (fn [c]
        (def ufile (c :ufile))
        (spit ufile (string (slurp ufile) "\n## Log\n- 2026-01-01 initialized\n- owner (" O1 "): from before\n"))
        (def chk (ok (run (c :dir) "check")))
        (check (string/find "ok (" (chk :stdout)) (chk :stdout))
        (check (not (string/find "warn" (chk :stdout))) (chk :stdout))
        # O1 in legacy Log is recognized as applied-uncommitted, refused on retry, and shown by dig
        (check (= "applied-uncommitted pending" (states-in c)) (states-in c))
        (check (not= 0 ((apply-in c O1) :status)))
        (check (string/find (string ".work/task/" (c :unit) "-work/STATE.md")
                            ((ok (run-with (c :env) (c :dir) "dig" O1)) :stdout)))
        # applying O2 creates ## Notes while leaving legacy ## Log untouched
        (ok (apply-in c O2))
        (def after (string (slurp ufile)))
        (check (string/find (string "## Log\n- 2026-01-01 initialized\n- owner (" O1 "): from before\n") after) after)
        (check (string/find (string "## Notes\n- owner (" O2 "): from now\n") after) after)
        (check (= "applied-uncommitted applied-uncommitted" (states-in c)) (states-in c))
        # staging STATE.md emits both directives in trailers
        (git-in (c :dir) "add" ufile)
        (def t ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (string/find (string "Directive: " O1) t) t)
        (check (string/find (string "Directive: " O2) t) t)))
    # In a no-history root, a closed DESIGN.md or decision holding a Notes mark never counts as applied.
    (without-history
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "fake"})]
      (fn [c]
        (def closed-dir (string (c :dir) "/.mine/closed/task/" (c :unit) "-private"))
        (os/mkdir (string (c :dir) "/.mine/closed"))
        (os/mkdir (string (c :dir) "/.mine/closed/task"))
        (os/mkdir closed-dir)
        (spit (string closed-dir "/DESIGN.md") (string "# design\n\n## Notes\n- owner (" O1 "): fake\n"))
        (check (= "pending" (states-in c)) (states-in c))))))

(test "trailers verifies staged blob content for edits and staged deletions for drops"
  (fn []
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "check blob"})
        (directive-line O2 "drop" ($ :backlog) ($ :main) {"why" "obsolete"})]
      (fn [c]
        (def dir (c :dir))
        (def udir (string/slice (c :ufile) 0 (- (length (c :ufile)) (length "/STATE.md"))))
        (spit (string udir "/DESIGN.md") "# design\n")
        (ok (apply-in c O1))
        # unstage STATE.md and stage only DESIGN.md -> Directive: O1 must NOT appear
        (git-in dir "reset" "-q" "HEAD" "--" (c :ufile))
        (git-in dir "add" (string udir "/DESIGN.md"))
        (def t1 ((ok (run-with (c :env) dir "trailers")) :stdout))
        (check (string/find (string "Work: " (c :unit)) t1) t1)
        (check (not (string/find (string "Directive: " O1) t1)) (string "DESIGN.md should not emit Directive: " t1))
        # stage an unmarked STATE.md while marked STATE.md is on disk -> Directive: O1 must NOT appear
        (def marked-text (string (slurp (c :ufile))))
        (spit (c :ufile) (string/replace (string "- owner (" O1 "): check blob\n") "" marked-text))
        (git-in dir "add" (c :ufile))
        (spit (c :ufile) marked-text)
        (def t2 ((ok (run-with (c :env) dir "trailers")) :stdout))
        (check (not (string/find (string "Directive: " O1) t2)) (string "unmarked staged STATE.md should not emit Directive: " t2))
        # stage the marked STATE.md -> Directive: O1 appears
        (git-in dir "add" (c :ufile))
        (def t3 ((ok (run-with (c :env) dir "trailers")) :stdout))
        (check (string/find (string "Directive: " O1) t3) t3)
        # drop: unstaging the deletion suppresses Directive: O2; re-staging emits it
        (ok (apply-in c O2))
        (check (string/find (string "Directive: " O2) ((ok (run-with (c :env) dir "trailers")) :stdout)))
        (git-in dir "reset" "-q" "HEAD" "--" (c :bfile))
        (check (not (string/find (string "Directive: " O2) ((ok (run-with (c :env) dir "trailers")) :stdout)))
               "unstaged drop must not emit Directive:")
        (git-in dir "add" "-A" "--" (c :bfile))
        (check (string/find (string "Directive: " O2) ((ok (run-with (c :env) dir "trailers")) :stdout)))))))

(test "trailers ignores lookalike code paths and closed/ copies; hooks and trailers never load out-of-band roots"
  (fn []
    (with-repo
      (fn [dir]
        (def real-id (new-id dir "task" "real" "--execute"))
        (def fake-id "U-AAAAAAAAAAAAAAAA")
        (def fake-dir (string dir "/src/task/" fake-id "-fake"))
        (os/mkdir (string dir "/src"))
        (os/mkdir (string dir "/src/task"))
        (os/mkdir fake-dir)
        (spit (string fake-dir "/STATE.md") "not a work item\n")
        (def closed-dir (string dir "/.work/closed/task/" fake-id "-old"))
        (os/mkdir (string dir "/.work/closed"))
        (os/mkdir (string dir "/.work/closed/task"))
        (os/mkdir closed-dir)
        (spit (string closed-dir "/STATE.md") "archived\n")
        # point dev-proc.root at an out-of-band root with an unreadable/broken STATE.md
        (def oob (tmp-dir))
        (defer (sh/rm oob)
          (os/mkdir (string oob "/task"))
          (os/mkdir (string oob "/task/U-BBBBBBBBBBBBBBBB-bad"))
          (symlink "/no/such/target" (string oob "/task/U-BBBBBBBBBBBBBBBB-bad/STATE.md"))
          (git-in dir "config" "dev-proc.root" oob)
          (git-in dir "add" "src" ".work/closed")
          (def t (ok (run dir "trailers")))
          (check (= "" (t :stdout)) (string "unexpected trailers: " (t :stdout)))
          (def h (ok (run-with STRICT-ENV dir "check" "--staged" "--hook")))
          (check (not (string/find "U-BBBBBBBBBBBBBBBB" (h :stdout))) (h :stdout))
          (spit (string dir "/msg") (string "work\n\nWork: " real-id "\n"))
          (def m (ok (run-with STRICT-ENV dir "check-msg" "msg")))
          (check (= "" (m :stdout)) (m :stdout)))))))

(test "write-doc leaves no temp files and parallel code-only worker branches merge with zero .work/ conflicts"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "slice" "parallel" "--execute"))
        (ok (run dir "note" id "evidence" "setup"))
        (def udir (string dir "/.work/slice/" id "-parallel"))
        (check (not (find |(string/has-prefix? ".dev-proc-tmp-" $) (os/dir udir))) "no temp files left behind")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "open slice\n\nWork: " id))
        (def main-branch (string/trim (sh/exec-slurp "git" "-C" dir "symbolic-ref" "--short" "HEAD")))
        (ok (run dir "hooks" "install"))
        # worker A branch: code-only commit with Work: trailer, no STATE.md edit
        (git-in dir "checkout" "-q" "-b" "worker-a" main-branch)
        (spit (string dir "/a.txt") "from A\n")
        (git-in dir "add" "a.txt")
        (check (= 0 ((run-with STRICT-ENV dir "check" "--staged" "--hook") :status)))
        (git-in dir "commit" "-q" "-m" "worker a change" "--trailer" (string "Work: " id))
        # worker B branch from same base: code-only commit with Work: trailer, no STATE.md edit
        (git-in dir "checkout" "-q" "-b" "worker-b" main-branch)
        (spit (string dir "/b.txt") "from B\n")
        (git-in dir "add" "b.txt")
        (check (= 0 ((run-with STRICT-ENV dir "check" "--staged" "--hook") :status)))
        (git-in dir "commit" "-q" "-m" "worker b change" "--trailer" (string "Work: " id))
        # merge both cleanly into main with zero conflicts
        (git-in dir "checkout" "-q" main-branch)
        (git-in dir "merge" "-q" "--no-ff" "-m" "merge worker-a" "worker-a")
        (git-in dir "merge" "-q" "--no-ff" "-m" "merge worker-b" "worker-b")
        (check (= "from A\n" (string (slurp (string dir "/a.txt")))))
        (check (= "from B\n" (string (slurp (string dir "/b.txt")))))
        (def rep (json/decode (string ((ok (run dir "report" "--json")) :stdout))))
        (def u (find |(= id ($ "id")) (rep "units")))
        (check (= 3 (u "commits")) (string/format "%q" u))))))

(test "write-doc preserves restrictive permissions and refuses read-only files and unwritable dirs"
  (fn []
    (with-repo
      (fn [dir]
        (def id (new-id dir "task" "perms" "--execute"))
        (def file (unit-file dir "task/perms"))
        (def udir (string dir "/.work/task/" id "-perms"))
        (os/chmod file 8r600)
        (ok (run dir "note" id "evidence" "private"))
        (check (= "rw-------" (os/stat file :permissions)) (os/stat file :permissions))
        (check (not (find |(string/has-prefix? ".dev-proc-tmp-" $) (os/dir udir))) "no temp file left")
        # root bypasses DAC permission checks, so only run read-only refusal checks as non-root
        (when (not= "0" (string/trim (sh/exec-slurp "id" "-u")))
          (def before (string (slurp file)))
          (defer (os/chmod file 8r600)
            (os/chmod file 8r444)
            (def ro (run dir "note" id "evidence" "should fail"))
            (check (not= 0 (ro :status)) "read-only STATE.md must not be replaced")
            (check (= before (string (slurp file))) "read-only STATE.md unchanged")
            (check (not (find |(string/has-prefix? ".dev-proc-tmp-" $) (os/dir udir))) "no temp file left"))
          (defer (os/chmod udir 8r755)
            (os/chmod udir 8r555)
            (def rdir (run dir "note" id "evidence" "no tmp"))
            (check (not= 0 (rdir :status)) "unwritable unit dir fails cleanly")
            (check (= before (string (slurp file))) "file intact after failed temp creation")))))))

(test "fenced headings/marks do not count; repeated Notes, CRLF marks, malformed frontmatter and closed/ filtering work"
  (fn []
    # Fenced ## Notes example and fenced mark inside real ## Notes never mark a directive; apply writes outside fences
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "real note"})
        (directive-line O2 "note" ($ :unit) ($ :main) {"text" "second note"})]
      (fn [c]
        (def ufile (c :ufile))
        (spit ufile (string (slurp ufile)
                            "\n```markdown\n## Notes\n- owner (" O1 "): fenced example\n```\n"
                            "~~~\n## Notes\n- owner (" O2 "): tilde example\n~~~\n"))
        (check (= "pending pending" (states-in c)) (states-in c))
        (ok (apply-in c O1))
        (def after (string (slurp ufile)))
        (check (= "applied-uncommitted pending" (states-in c)) (states-in c))
        # The fenced example stayed intact and the real ## Notes was appended after it
        (check (string/find "~~~\n\n## Notes\n- owner (" after) after)
        # A fenced mark inside the real ## Notes (including one after a 4-space-indented fake closer) does not mark O2
        (spit ufile (string after "\n```\n    ```\n- owner (" O2 "): inside notes fence\n```\n"))
        (check (= "applied-uncommitted pending" (states-in c)) (states-in c))
        # Repeated ## Notes section and CRLF mark are both recognized
        (spit ufile (string (string/replace-all "\n" "\r\n" (string (slurp ufile)))
                            "\r\n## Notes\r\n- owner (" O2 "): crlf second section\r\n"))
        (check (= "applied-uncommitted applied-uncommitted" (states-in c)) (states-in c))))
    # Unclosed code fence at EOF: apply refuses before writing or archiving an unreadable mark
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "blocked by open fence"})]
      (fn [c]
        (spit (c :ufile) (string (slurp (c :ufile)) "\n```\nunclosed code block\n"))
        (def before (string (slurp (c :ufile))))
        (def r (apply-in c O1))
        (check (not= 0 (r :status)) "apply must refuse when mark would land inside unclosed fence")
        (check (string/find "unclosed code fence" (r :stderr)) (r :stderr))
        (check (= before (string (slurp (c :ufile)))) "document unchanged on refusal")))
    (without-history
      |[(directive-line O1 "drop" ($ :backlog) ($ :main) {"why" "drop on unclosed fence"})]
      (fn [c]
        (spit (c :bfile) (string (slurp (c :bfile)) "\n```\nunclosed\n"))
        (def before (string (slurp (c :bfile))))
        (def r (apply-in c O1))
        (check (not= 0 (r :status)) "no-history drop must refuse before archiving an unreadable mark")
        (check (string/find "unclosed code fence" (r :stderr)) (r :stderr))
        (check (= before (string (slurp (c :bfile)))) "backlog item stayed intact and unarchived")))
    # Malformed/unclosed frontmatter cannot spoof a mark in active docs or staged docs
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "hi"})]
      (fn [c]
        (spit (c :ufile) (string "---\nphase: execute\n## Notes\n- owner (" O1 "): spoof\n"))
        (check (= "pending" (states-in c)) (states-in c))
        (git-in (c :dir) "add" (c :ufile))
        (check (not (string/find (string "Directive: " O1) ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))))))
    # Unrelated archived files and marks copied into another unit's closed STATE.md do not mark a target
    (without-history
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "hi"})]
      (fn [c]
        (def closed (string (c :dir) "/.mine/closed"))
        (os/mkdir closed)
        (os/mkdir (string closed "/junk"))
        (os/mkdir (string closed "/notes"))
        (os/mkdir (string closed "/task"))
        (os/mkdir (string closed "/task/U-AAAAAAAAAAAAAAAA-other"))
        (def bogus (string "---\nphase: finalize\n---\n\n# other\n\n## Notes\n- owner (" O1 "): copied\n"))
        (spit (string closed "/junk/STATE.md") bogus)
        (spit (string closed "/notes/B-AAAAAAAAAAAAAAAA-fake.md") bogus)
        (spit (string closed "/task/U-AAAAAAAAAAAAAAAA-other/STATE.md") bogus)
        (check (= "pending" (states-in c)) (states-in c))
        # Unclosed frontmatter in the target's own closed STATE.md does not mark it either
        (os/mkdir (string closed "/task/" (c :unit) "-private"))
        (spit (string closed "/task/" (c :unit) "-private/STATE.md")
              (string "---\nphase: finalize\n## Notes\n- owner (" O1 "): unclosed\n"))
        (check (= "pending" (states-in c)) (states-in c))))))

(test "trailers reads staged index independently of worktree, validates structured verbs, and handles drop + rename"
  (fn []
    # Index-only marked change (worktree reverted to HEAD after staging) still emits Directive:
    (with-directives
      |[(directive-line O1 "note" ($ :unit) ($ :main) {"text" "staged only"})]
      (fn [c]
        (def before (string (slurp (c :ufile))))
        (ok (apply-in c O1))
        (spit (c :ufile) before)
        (check (not (string/find O1 (string (slurp (c :ufile))))) "worktree reverted")
        (def t ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (string/find (string "Directive: " O1) t) (string "index-only mark should emit Directive: " t))))
    # Mark-only partial staging for phase, priority, and release does NOT emit Directive:
    (with-directives
      |[(directive-line O1 "phase" ($ :unit) ($ :main) {"from" "initialize" "to" "execute"})
        (directive-line O2 "priority" ($ :backlog) ($ :main) {"from" nil "to" "3"})
        (directive-line O3 "release" ($ :unit) ($ :main) {"from" "owner"})]
      (fn [c]
        (add-field (c :ufile) "awaiting: owner")
        (git-in (c :dir) "add" (c :ufile))
        (git-in (c :dir) "commit" "-q" "-m" "hold")
        (def u-orig (string (slurp (c :ufile))))
        (def b-orig (string (slurp (c :bfile))))
        # Stage marks only without the frontmatter changes
        (spit (c :ufile) (string u-orig "\n## Notes\n- owner (" O1 "): phase initialize → execute\n- owner (" O3 "): awaiting released\n"))
        (spit (c :bfile) (string/replace "## Notes\nTODO" (string "## Notes\n- owner (" O2 "): priority none → 3") b-orig))
        (git-in (c :dir) "add" (c :ufile) (c :bfile))
        (def t1 ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (not (string/find (string "Directive: " O1) t1)) (string "phase mark-only leaked: " t1))
        (check (not (string/find (string "Directive: " O2) t1)) (string "priority mark-only leaked: " t1))
        (check (not (string/find (string "Directive: " O3) t1)) (string "release mark-only leaked: " t1))
        # Now stage the real frontmatter changes too -> all three emit
        (spit (c :ufile) (string/replace "awaiting: owner\n" "" (string/replace "phase: initialize" "phase: execute" (string (slurp (c :ufile))))))
        (add-field (c :bfile) "priority: '3'")
        (git-in (c :dir) "add" (c :ufile) (c :bfile))
        (def t2 ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (string/find (string "Directive: " O1) t2) t2)
        (check (string/find (string "Directive: " O2) t2) t2)
        (check (string/find (string "Directive: " O3) t2) t2)))
    # Drop deletion paired with an identical new file elsewhere (git rename detection) still emits Directive:
    (with-directives
      |[(directive-line O1 "drop" ($ :backlog) ($ :main) {"why" "moved out"})]
      (fn [c]
        (def copy-path (string (c :dir) "/copied-backlog.md"))
        (spit copy-path (slurp (c :bfile)))
        (git-in (c :dir) "add" copy-path)
        (ok (apply-in c O1))
        (def t ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (string/find (string "Directive: " O1) t) (string "drop + rename should emit Directive: " t))))
    # Same-ID backlog rename inside the same root (including a pathspec-sensitive directory) must NOT emit drop Directive:
    (with-directives
      |[(directive-line O1 "drop" ($ :backlog) ($ :main) {"why" "pending drop"})]
      (fn [c]
        (def renamed (string (c :dir) "/.work/backlog/" (c :backlog) "-renamed.md"))
        (os/rename (c :bfile) renamed)
        (git-in (c :dir) "add" "-A" "--" ".work/backlog")
        (def t ((ok (run-with (c :env) (c :dir) "trailers")) :stdout))
        (check (not (string/find (string "Directive: " O1) t))
               (string "same-ID backlog rename must not emit drop Directive: " t))))
    (with-repo
      (fn [dir]
        (def sub (string dir "/pkg[1]"))
        (os/mkdir sub)
        (ok (run dir "init" sub))
        (def bid (string/trim ((ok (run sub "record" "backlog" "Bracketed" "--id")) :stdout)))
        (def bfile (string sub "/.work/backlog/" (find |(string/has-prefix? bid $) (os/dir (string sub "/.work/backlog")))))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "nested backlog")
        (def main (string (os/realpath dir)))
        (channel-home [(directive-line O1 "drop" bid main {"why" "pending drop"})]
          (fn [ch]
            (def env (directives-env dir ch))
            (os/rename bfile (string sub "/.work/backlog/" bid "-renamed.md"))
            (git-in dir "add" "-A" "--" ":(literal)pkg[1]/.work/backlog")
            (def t ((ok (run-with env dir "trailers")) :stdout))
            (check (not (string/find (string "Directive: " O1) t))
                   (string "same-ID rename in pathspec-sensitive dir emitted drop Directive: " t))))))))

(test "broken .dev-proc.toml keeps dev-proc.root=.work private, refuses fallback trailers, and oob roots spend no budget"
  (fn []
    # Configured .work + broken .dev-proc.toml: still out-of-band for hooks and trailers
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".work")
        (spit (string dir "/.dev-proc.toml") "work_dir = 123\n")
        (def secret-dir (string dir "/.work/task/U-AAAAAAAAAAAAAAAA-secret"))
        (os/mkdir (string dir "/.work/task"))
        (os/mkdir secret-dir)
        (spit (string secret-dir "/STATE.md") "---\nphase: execute\n---\n# secret\n")
        (git-in dir "add" ".work/task")
        (def t (ok (run dir "trailers")))
        (check (= "" (t :stdout) (t :stderr)) (string "out-of-band .work leaked: " (t :stdout) (t :stderr)))
        (def h (ok (run-with STRICT-ENV dir "check" "--staged" "--hook")))
        (check (= "" (string (h :stdout) (h :stderr))) (string "hook spoke on oob .work: " (h :stdout) (h :stderr)))
        (spit (string dir "/msg") "commit\n")
        (def m (ok (run-with STRICT-ENV dir "check-msg" "msg")))
        (check (= "" (m :stdout)) (m :stdout))))
    # Broken .dev-proc.toml without dev-proc.root: refused root never supplies trailer candidates
    (with-repo
      (fn [dir]
        (spit (string dir "/.dev-proc.toml") "work_dir = 123\n")
        (def fake-dir (string dir "/.work/task/U-AAAAAAAAAAAAAAAA-fake"))
        (os/mkdir (string dir "/.work/task"))
        (os/mkdir fake-dir)
        (spit (string fake-dir "/STATE.md") "---\nphase: execute\n---\n# fake\n")
        (git-in dir "add" ".work/task")
        (def t (ok (run dir "trailers")))
        (check (= "" (t :stdout)) (string "refused root supplied trailers: " (t :stdout)))
        (check (not= 0 ((run dir "check") :status)) "check still reports broken .dev-proc.toml")))
    # Private out-of-band root larger than the 64 MiB command read budget is never loaded by hooks or trailers
    (with-repo
      (fn [dir]
        (def real-id (new-id dir "task" "team" "--execute"))
        (def oob (tmp-dir))
        (defer (sh/rm oob)
          (os/mkdir (string oob "/backlog"))
          # 68 files of ~1,000,031 B each (< 1 MiB per doc, ~64.85 MiB total > 64 MiB MAX-RUN-BYTES)
          (def b32 "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
          (for i 0 68
            (def tag (string/from-bytes (b32 (div i 32)) (b32 (% i 32))))
            (big-file (string oob "/backlog/B-AAAAAAAAAAAA" tag "AA-big-" i ".md") 1000000))
          (git-in dir "config" "dev-proc.root" oob)
          # Sanity check: plain `check` (which DOES load oob) hits the 64 MiB budget cap
          (def c (run dir "check"))
          (check (not= 0 (c :status)) "plain check should fail when oob exceeds 64 MiB budget")
          (check (string/find "past the 64 MiB" (c :stdout)) (c :stdout))
          (spit (string dir "/code.txt") "x\n")
          (git-in dir "add" "code.txt")
          (def h (ok (run-with STRICT-ENV dir "check" "--staged" "--hook")))
          (check (string/find "ok (1 root)" (h :stdout)) (h :stdout))
          (def t (ok (run dir "trailers")))
          (check (= "" (t :stdout)) (t :stdout))
          (spit (string dir "/msg") (string "work\n\nWork: " real-id "\n"))
          (def m (ok (run-with STRICT-ENV dir "check-msg" "msg")))
          (check (= "" (m :stdout)) (m :stdout)))))))

(test "log lists direct unit commits (trailer + path union), survives rescope and --no-ff close, sorts before --limit, and escapes subjects"
  (fn []
    (with-repo
      (fn [dir]
        (defn commit-at [ts msg & paths]
          (each p paths (git-in dir "add" "-A" p))
          (def env (merge (table/clone (os/environ))
                          {"GIT_AUTHOR_DATE" ts "GIT_COMMITTER_DATE" ts}))
          (def p (os/spawn ["git" "-C" dir "commit" "-q" "--allow-empty" "-m" msg] :pe (merge env {:out :pipe :err :pipe})))
          (def [_ e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
          (check (= 0 (os/proc-wait p)) (string "commit failed: " e)))

        # Baseline commit on main
        (spit (string dir "/README.md") "hi\n")
        (commit-at "2026-10-01T10:00:00Z" "init repo" "README.md" ".work")

        # 1. Active unit: path-only, trailer-only, both, rescope, prose-only mention, lookalike path, ANSI subject
        (def u (new-id dir "task" "alpha" "--execute"))
        # Path-only commit (no Work: trailer)
        (commit-at "2026-10-02T10:00:00Z" "create alpha state (no trailer)" ".work")
        # Prose mention ONLY (should NOT match) and lookalike non-unit path (should NOT match)
        (os/mkdir (string dir "/docs"))
        (os/mkdir (string dir "/docs/" u "-notes"))
        (spit (string dir "/docs/" u "-notes/readme.md") "notes\n")
        (commit-at "2026-10-03T10:00:00Z" (string "mention " u " in prose without trailer") "docs")
        # Code-only commit with Work: trailer ONLY
        (spit (string dir "/code.txt") "v1\n")
        (commit-at "2026-10-04T10:00:00Z" (string "code change 1\n\nWork: " u) "code.txt")
        # Rescope commit touching unit folder AND carrying Work: trailer (matched both)
        (ok (run dir "rescope" "task/alpha" "--type" "slice" "--name" "alpha-big"))
        (commit-at "2026-10-05T10:00:00Z" (string "rescope alpha\n\nWork: " u) ".work")
        # Newer path-only commit with ANSI escape sequence in subject (tests escaping AND --limit after union!)
        (ok (run dir "note" "slice/alpha-big" "evidence" "proof"))
        (commit-at "2026-10-06T10:00:00Z" "update \x1b[31mred\x1b[0m evidence" ".work")

        # Query by active label and by id
        (def j-label (json/decode ((ok (run dir "log" "slice/alpha-big" "--json")) :stdout)))
        (def j-id (json/decode ((ok (run dir "log" u "--json")) :stdout)))
        (check (deep= j-label j-id) "label and id return identical JSON")
        (check (= 4 (length j-id)) (string/format "expected 4 commits, got %q" j-id))
        # Newest first
        (check (= "update \x1b[31mred\x1b[0m evidence" (get-in j-id [0 "subject"])))
        (check (deep= @["path"] (get-in j-id [0 "matched"])))
        (check (= "rescope alpha" (get-in j-id [1 "subject"])))
        (check (deep= @["trailer" "path"] (get-in j-id [1 "matched"])))
        (check (= "code change 1" (get-in j-id [2 "subject"])))
        (check (deep= @["trailer"] (get-in j-id [2 "matched"])))
        (check (= "create alpha state (no trailer)" (get-in j-id [3 "subject"])))
        (check (deep= @["path"] (get-in j-id [3 "matched"])))
        # Ensure prose-only / lookalike commit was excluded
        (check (not (some |(string/find "prose" ($ "subject")) j-id)))

        # --limit is applied AFTER union and sorting (newest is path-only, 2nd is trailer+path, 3rd is trailer-only)
        (def lim1 (json/decode ((ok (run dir "log" u "--limit" "1" "--json")) :stdout)))
        (check (= 1 (length lim1)))
        (check (= (get-in j-id [0 "sha"]) (get-in lim1 [0 "sha"])))
        (def lim2 (json/decode ((ok (run dir "log" u "--limit" "2" "--json")) :stdout)))
        (check (= 2 (length lim2)))
        (check (= (get-in j-id [1 "sha"]) (get-in lim2 [1 "sha"])))

        # --since filters commits
        (def since (json/decode ((ok (run dir "log" u "--since" "2026-10-05T00:00:00Z" "--json")) :stdout)))
        (check (= 2 (length since)) (string/format "%q" since))

        # Human output escapes ANSI / control characters
        (def human (ok (run dir "log" u "--limit" "1")))
        (check (not (string/find "\x1b" (human :stdout))) (string "raw ESC leaked: " (string/format "%q" (human :stdout))))
        (check (string/find "\\x1b[31mred\\x1b[0m" (human :stdout)) (human :stdout))

        # 2. Closed unit created AND closed on a --no-ff merged branch (verifies --full-history!)
        (git-in dir "checkout" "-qb" "feat/branch-unit")
        (def bu (new-id dir "task" "ephemeral" "--execute"))
        (commit-at "2026-10-07T10:00:00Z" "open ephemeral on branch (path only)" ".work")
        (spit (string dir "/feat.txt") "ok\n")
        (commit-at "2026-10-08T10:00:00Z" (string "implement feature\n\nWork: " bu) "feat.txt")
        (ok (run dir "phase" bu "finalize"))
        (commit-at "2026-10-09T10:00:00Z" (string "finalize ephemeral\n\nWork: " bu) ".work")
        (ok (run dir "close" bu))
        (commit-at "2026-10-10T10:00:00Z" "close ephemeral (path only)" ".work")
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "--no-ff" "-q" "feat/branch-unit" "-m" "Merge feat/branch-unit")

        # Query closed unit by id: must see ALL 4 commits including path-only create & close!
        (def closed-log (json/decode ((ok (run dir "log" bu "--json")) :stdout)))
        (check (= 4 (length closed-log)) (string/format "expected 4 closed branch commits, got %q" closed-log))
        (check (= "close ephemeral (path only)" (get-in closed-log [0 "subject"])))
        (check (deep= @["path"] (get-in closed-log [0 "matched"])))
        (check (= "open ephemeral on branch (path only)" (get-in closed-log [3 "subject"])))
        (check (deep= @["path"] (get-in closed-log [3 "matched"])))

        # Non-active label is rejected with exit 2
        (def closed-lbl (run dir "log" "task/ephemeral"))
        (check (= 2 (closed-lbl :status)) (string/format "%q" closed-lbl))
        (check (string/find "use a unit id" (closed-lbl :stderr)) (closed-lbl :stderr))

        # Validation errors exit 2
        (each bad-args [["log"]
                        ["log" u "extra"]
                        ["log" "not-a-unit"]
                        ["log" "D-AAAAAAAAAAAAAAAA"]
                        ["log" u "--limit" "0"]
                        ["log" u "--limit" "-1"]
                        ["log" u "--limit" "abc"]
                        ["log" u "--limit" ""]
                        ["log" u "--limit" "01"]
                        ["log" u "--since" ""]]
          (def r (run dir ;bad-args))
          (check (= 2 (r :status)) (string (string/join bad-args " ") " exited " (r :status) ": " (r :stderr))))

        # Completion knows log, --limit, and unit labels
        (check (index-of "log" (values-of dir "lo")))
        (check (index-of "--limit" (values-of dir "log" "--")))
        (check (index-of "slice/alpha-big" (values-of dir "log" "")))

        # note <unit> log points at dev-proc log
        (def nl (run dir "note" u "log" "something"))
        (check (= 2 (nl :status)))
        (check (string/find "dev-proc log <unit>" (nl :stderr)) (nl :stderr))))))

(test "log handles unborn HEAD, no-history roots cleanly (exit 0) and fails loudly on refused git repos"
  (fn []
    # Unborn HEAD in a fresh git repo
    (with-repo
      (fn [dir]
        (def u (new-id dir "task" "unborn"))
        (def h (ok (run dir "log" u)))
        (check (string/find "no commits for" (h :stdout)) (h :stdout))
        (check (deep= @[] (json/decode ((ok (run dir "log" u "--json")) :stdout))))))
    # Outside any git repo (no history)
    (def loose (tmp-dir))
    (defer (sh/rm loose)
      (ok (run loose "init"))
      (def u (new-id loose "task" "outside"))
      (def h (ok (run loose "log" u)))
      (check (string/find "no git history" (h :stdout)) (h :stdout))
      (check (deep= @[] (json/decode ((ok (run loose "log" u "--json")) :stdout)))))
    # Git-ignored out-of-band root inside a git repo (no history)
    (with-repo
      (fn [dir]
        (git-in dir "config" "dev-proc.root" ".mine")
        (spit (string dir "/.git/info/exclude") ".mine/\n")
        (ok (run dir "init"))
        (def u (new-id dir "task" "ignored"))
        (def h (ok (run dir "log" u)))
        (check (string/find "no git history" (h :stdout)) (h :stdout))
        (check (deep= @[] (json/decode ((ok (run dir "log" u "--json")) :stdout))))))
    # Broken / refused .git repo fails loudly (never treated as no-history)
    (def broken (tmp-dir))
    (defer (sh/rm broken)
      (ok (run broken "init"))
      (def u (new-id broken "task" "broken"))
      (spit (string broken "/.git") "gitdir: /nonexistent-dev-proc-gitdir\n")
      (def r (run broken "log" u))
      (check (not= 0 (r :status)) (string "expected failure on refused git repo: " (r :stdout)))
      (check (string/find "git refuses the repo" (r :stderr)) (r :stderr)))))

(test "squash-merge workflow: unit lifecycle on main + squashed code PR with preserved Work: trailer stays visible to log and report"
  (fn []
    (with-repo
      (fn [dir]
        (spit (string dir "/app.txt") "base\n")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "base")
        # Open unit on main
        (def u (new-id dir "slice" "squash-demo" "--execute"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "open squash-demo\n\nWork: " u))
        # Feature branch makes multiple code-only commits
        (git-in dir "checkout" "-qb" "feat/squash-demo")
        (spit (string dir "/app.txt") "step 1\n")
        (git-in dir "add" "app.txt")
        (git-in dir "commit" "-qm" (string "wip 1\n\nWork: " u))
        (spit (string dir "/app.txt") "step 2\n")
        (git-in dir "add" "app.txt")
        (git-in dir "commit" "-qm" (string "wip 2\n\nWork: " u))
        # Squash-merge feature branch back onto main, preserving the Work: trailer
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "--squash" "-q" "feat/squash-demo")
        (git-in dir "commit" "-qm" (string "feat: squash-demo implementation\n\nWork: " u))
        # Finalize and close unit on main
        (ok (run dir "phase" u "finalize"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "finalize squash-demo\n\nWork: " u))
        (ok (run dir "close" u))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "close squash-demo\n\nWork: " u))

        # Both dp log and dp report see the full lifecycle and squashed code commit
        (def lg (json/decode ((ok (run dir "log" u "--json")) :stdout)))
        (check (= 4 (length lg)) (string/format "%q" lg))
        (check (some |(= (get $ "subject") "feat: squash-demo implementation") lg) (string/format "%q" lg))
        (def rep (json/decode ((ok (run dir "report" "HEAD~4..HEAD" "--json")) :stdout)))
        (def row (find |(= ($ "id") u) (rep "units")))
        (check row (string/format "%q" rep))
        (check (= "delivered" (row "outcome")))
        (check (= 4 (row "commits")))))))

(test "awaiting_since exports in status --json, clears on release and directive apply, and validates in check"
  (fn []
    (with-repo
      (fn [dir]
        (def u (new-id dir "task" "waiting" "--execute"))
        (def free (new-id dir "task" "free" "--execute"))
        (def ufile (unit-file dir "task/waiting"))
        # Omitted when unset
        (check (not (has-key? (status-json dir "task/waiting") "awaiting_since")))
        (def by-lbl (tabseq [x :in ((status-json dir) "units")] (x "label") x))
        (check (not (has-key? (by-lbl "task/waiting") "awaiting_since")))
        # Valid calendar date + awaiting: exported in unit and root JSON, passes check cleanly
        (add-front ufile "awaiting: owner\nawaiting_since: 2024-02-29")
        (check (= "2024-02-29" ((status-json dir "task/waiting") "awaiting_since")))
        (def by-lbl2 (tabseq [x :in ((status-json dir) "units")] (x "label") x))
        (check (= "2024-02-29" (get-in by-lbl2 ["task/waiting" "awaiting_since"])))
        (check (not (has-key? (by-lbl2 "task/free") "awaiting_since")))
        (def ok-chk (ok (run dir "check")))
        (check (not (string/find "warn" (ok-chk :stdout))) (ok-chk :stdout))

        # dp release clears both awaiting and awaiting_since
        (ok (run dir "release" u))
        (def after-rel (status-json dir u))
        (check (not (has-key? after-rel "awaiting")))
        (check (not (has-key? after-rel "awaiting_since")))
        (check (not (string/find "awaiting_since" (slurp ufile))))

        # dp apply of a release directive also clears both awaiting and awaiting_since
        (add-front ufile "awaiting: owner\nawaiting_since: 2026-12-21")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "hold\n\nWork: " u))
        (channel-home [(directive-line O1 "release" u (string (os/realpath dir)) {"from" "owner"})]
          (fn [channel]
            (def env (directives-env dir channel))
            (ok (apply-in {:dir dir :env env} O1))
            (def text (string (slurp ufile)))
            (check (not (string/find "awaiting:" text)) text)
            (check (not (string/find "awaiting_since:" text)) text)
            (check (string/find (string "owner (" O1 "): awaiting released") text) text)
            # trailers still detects the staged release directive
            (def tr (ok (run-with env dir "trailers")))
            (check (string/find (string "Directive: " O1) (tr :stdout)) (tr :stdout))))

        # Orphaned awaiting_since without awaiting warns in check
        (add-front ufile "awaiting_since: 2026-12-21")
        (def orphan (ok (run dir "check")))
        (check (string/find "awaiting_since is set, but awaiting is not" (orphan :stdout)) (orphan :stdout))

        # Singleton YAML list awaiting_since: [2026-11-08] is rejected by check AND omitted from status --json
        (spit ufile (string/replace "awaiting_since: 2026-12-21" "awaiting: owner\nawaiting_since: [2026-11-08]" (slurp ufile)))
        (def list-chk (run dir "check"))
        (check (not= 0 (list-chk :status)) (list-chk :stdout))
        (check (string/find "must be a valid YYYY-MM-DD date" (list-chk :stdout)) (list-chk :stdout))
        (check (not (has-key? (status-json dir u) "awaiting_since")) "list awaiting_since must not export in unit JSON")
        (def by-lbl-list (tabseq [x :in ((status-json dir) "units")] (x "id") x))
        (check (not (has-key? (by-lbl-list u) "awaiting_since")) "list awaiting_since must not export in root JSON")

        # Partial staging of release directive: removing awaiting while leaving awaiting_since does NOT emit Directive:
        (spit ufile (string/replace "awaiting_since: [2026-11-08]" "awaiting_since: 2026-12-21" (slurp ufile)))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" (string "re-hold\n\nWork: " u))
        (channel-home [(directive-line O2 "release" u (string (os/realpath dir)) {"from" "owner"})]
          (fn [channel]
            (def env (directives-env dir channel))
            (def partial
              (string (string/replace "awaiting: owner\n" "" (string (slurp ufile)))
                      "\n## Notes\n- owner (" O2 "): awaiting released\n"))
            (spit ufile partial)
            (git-in dir "add" ufile)
            (def tr-partial (ok (run-with env dir "trailers")))
            (check (not (string/find (string "Directive: " O2) (tr-partial :stdout)))
                   (string "partial release with awaiting_since left behind should not emit Directive: " (tr-partial :stdout)))
            # Removing awaiting_since too completes the release -> Directive: emits
            (spit ufile (string/replace "awaiting_since: 2026-12-21\n" "" partial))
            (git-in dir "add" ufile)
            (def tr-full (ok (run-with env dir "trailers")))
            (check (string/find (string "Directive: " O2) (tr-full :stdout)) (tr-full :stdout))))

        # Untrusted control characters / newlines in awaiting_since are escaped in check output
        (spit ufile (string/replace (string/slice (slurp ufile) 0 (string/find "phase:" (slurp ufile)))
                                    "---\nawaiting: owner\nawaiting_since: \"2026-12-21\\n\\u001b[31mfake\"\n"
                                    (slurp ufile)))
        (def ctrl-chk (run dir "check"))
        (check (not= 0 (ctrl-chk :status)) (ctrl-chk :stdout))
        (check (not (string/find "\x1b" (ctrl-chk :stdout))) (string "raw ESC leaked in check: " (string/format "%q" (ctrl-chk :stdout))))
        (check (string/find "\\x0a\\x1b[31mfake" (ctrl-chk :stdout)) (ctrl-chk :stdout))
        (check (= 1 (length (filter |(not (empty? $)) (string/split "\n" (ctrl-chk :stdout)))))
               (string "newline forged extra check line: " (ctrl-chk :stdout)))

        # Malformed / impossible calendar dates fail check
        (each bad ["yesterday" "2026-02-29" "2026-02-30" "2026-13-01" "2026-04-31" "0000-01-01" "2026-1-5" ""]
          (spit ufile (string/replace (string/slice (slurp ufile) 0 (string/find "phase:" (slurp ufile)))
                                      (string "---\nawaiting: owner\nawaiting_since:" (if (= bad "") "" (string " " bad)) "\n")
                                      (slurp ufile)))
          (def bad-chk (run dir "check"))
          (check (not= 0 (bad-chk :status)) (string "expected error for awaiting_since=" bad ": " (bad-chk :stdout)))
          (check (string/find "must be a valid YYYY-MM-DD date" (bad-chk :stdout)) (bad-chk :stdout)))))))

(test "log captures merge-only conflict edits, ignores clean merges, handles log.showSignature=true, and queries nested repos"
  (fn []
    # 1. Conflict-resolution merge (no Work: trailer) IS included; ordinary clean merge is NOT; log.showSignature=true does not corrupt framing
    (with-repo
      (fn [dir]
        (def u (new-id dir "task" "mergetest" "--execute"))
        (def ufile (unit-file dir "task/mergetest"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "base unit")

        # Clean one-sided merge: side branch modifies STATE.md, main does not -> merge commit should NOT appear
        (git-in dir "checkout" "-qb" "clean-side")
        (ok (run dir "note" u "evidence" "from clean side"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "clean side edit")
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "--no-ff" "-q" "clean-side" "-m" "clean merge should not appear")

        # Two-sided conflict-free merge of non-overlapping edits to the same STATE.md:
        # merged STATE.md differs from every parent under git's combined diff -> counts as a path commit
        (git-in dir "checkout" "-qb" "two-sided-clean")
        (ok (run dir "note" u "harvest" "backlog: follow-up from side"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "two-sided side edit (harvest)")
        (git-in dir "checkout" "-q" "-")
        (ok (run dir "note" u "next" "two-sided main next"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "two-sided main edit (next)")
        (git-in dir "merge" "--no-ff" "-q" "two-sided-clean" "-m" "two-sided conflict-free same-file merge")

        # Conflict-resolution merge: both branches edit STATE.md, merge resolves differently without Work: trailer
        (git-in dir "checkout" "-qb" "conflict-side")
        (ok (run dir "note" u "next" "side plan"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "conflict side edit")
        (git-in dir "checkout" "-q" "-")
        (ok (run dir "note" u "next" "main plan"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "conflict main edit")
        (let [m (os/spawn ["git" "-C" dir "merge" "--no-ff" "-q" "conflict-side"] :p {:out :pipe :err :pipe})]
          (ev/gather (ev/read (m :out) :all) (ev/read (m :err) :all))
          (check (not= 0 (os/proc-wait m)) "expected merge conflict"))
        (def resolved (string "---\nphase: execute\nowner:\n  - t\ncreated: 2026-12-21\nsuccess_criteria:\n  - done\n---\n\n# task/mergetest\n\n## Next\nresolved combined plan\n"))
        (spit ufile resolved)
        (git-in dir "add" "-A")
        (git-in dir "commit" "-qm" "conflict merge resolution (no trailer)")

        # Signed commit object (gpgsig) + log.showSignature=true must not corrupt OID or framing in Pass 1 or Pass 2
        (defn git-out [& args]
          (def p (os/spawn ["git" "-C" dir ;args] :p {:out :pipe :err :pipe}))
          (def [o e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
          (check (= 0 (os/proc-wait p)) (string "git failed: " e))
          (string/trim (string (or o ""))))
        (git-in dir "config" "log.showSignature" "true")
        (ok (run dir "note" u "next" "after signed"))
        (git-in dir "add" "-A")
        (def tree (git-out "write-tree"))
        (def parent (git-out "rev-parse" "HEAD"))
        (def raw-commit
          (string "tree " tree "\nparent " parent "\n"
                  "author Test <test@example.com> 1797819000 +0000\n"
                  "committer Test <test@example.com> 1797819000 +0000\n"
                  "gpgsig -----BEGIN PGP SIGNATURE-----\n \n iQEzBAABCAAdFiEEAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n -----END PGP SIGNATURE-----\n\n"
                  "signed commit with trailer and path\n\nWork: " u "\n"))
        (def p-ho (os/spawn ["git" "-C" dir "hash-object" "-t" "commit" "-w" "--stdin"] :p {:in :pipe :out :pipe :err :pipe}))
        (ev/write (p-ho :in) raw-commit)
        (:close (p-ho :in))
        (def [signed-sha] (ev/gather (ev/read (p-ho :out) :all) (ev/read (p-ho :err) :all)))
        (check (= 0 (os/proc-wait p-ho)))
        (def sha (string/trim (string signed-sha)))
        (git-in dir "update-ref" "HEAD" sha)
        (git-in dir "reset" "--hard" "-q" "HEAD")

        (def lg (json/decode ((ok (run dir "log" u "--json")) :stdout)))
        (def subjects (map |($ "subject") lg))
        (check (index-of "signed commit with trailer and path" subjects) (string/format "%q" lg))
        (def signed-row (find |(= ($ "subject") "signed commit with trailer and path") lg))
        (check (= sha (signed-row "sha")) (string "signature corrupted sha: " (string/format "%q" signed-row)))
        (check (deep= @["trailer" "path"] (signed-row "matched")) (string/format "%q" signed-row))
        (check (index-of "conflict merge resolution (no trailer)" subjects)
               (string "conflict merge resolution missing: " (string/format "%q" lg)))
        (def two-sided-row (find |(= ($ "subject") "two-sided conflict-free same-file merge") lg))
        (check two-sided-row (string "two-sided combined merge missing: " (string/format "%q" lg)))
        (check (deep= @["path"] (two-sided-row "matched")) (string/format "%q" two-sided-row))
        (check (not (index-of "clean merge should not appear" subjects))
               (string "clean merge should not appear: " (string/format "%q" lg)))))

    # 2. Nested git repo under the current checkout (no save = true, not ignored) queries the nested repo's own history
    (with-repo
      (fn [outer]
        (spit (string outer "/outer.txt") "o\n")
        (git-in outer "add" "-A")
        (git-in outer "commit" "-qm" "outer init")
        (def nested (string outer "/nested"))
        (os/mkdir nested)
        (git-in nested "init" "-q")
        (ok (run nested "init"))
        (def nu (new-id nested "task" "inner" "--execute"))
        (git-in nested "add" "-A")
        (git-in nested "commit" "-qm" (string "nested unit commit\n\nWork: " nu))
        # Query from outer checkout via --root nested/.work (no save = true)
        (def lg (json/decode ((ok (run outer "log" "--root" (string nested "/.work") nu "--json")) :stdout)))
        (check (= 1 (length lg)) (string/format "expected nested repo commit, got %q" lg))
        (check (= "nested unit commit" (get-in lg [0 "subject"])))))))

(test "record refuses stray positionals and backlog flags it will not store, writing nothing"
  (fn []
    (with-repo
      (fn [dir]
        (defn dir-entries [sub]
          (def p (string dir "/.work/" sub))
          (if (os/stat p) (sorted (os/dir p)) @[]))
        (def before (tabseq [sub :in ["backlog" "decisions" "learnings"]] sub (dir-entries sub)))
        # Stray positionals (e.g. a body passed positionally or unquoted multi-word title) fail as usage errors.
        (each args [["record" "backlog" "My title" "## Why\nbody text"]
                    ["record" "decision" "My call" "extra"]
                    ["record" "learning" "Word" "two" "three"]
                    ["record" "learning" "Dash" "--read-if" "x" "--" "--bogus"]]
          (def r (run dir ;args))
          (check (= 2 (r :status)) (string/format "%q -> %q" args r))
          (check (= "" (r :stdout)) (string/format "%q stdout: %q" args (r :stdout)))
          (check (string/find "--body-file" (r :stderr)) (r :stderr)))
        # Backlog items do not store --ref or --read-if; passing them is a usage error.
        (each [flag val] [["--ref" "code.txt#thing"] ["--ref" ""] ["--read-if" "when touching x"] ["--read-if" ""]]
          (def r (run dir "record" "backlog" "Candidate" flag val))
          (check (= 2 (r :status)) (string/format "%q -> %q" [flag val] r))
          (check (= "" (r :stdout)) (r :stdout))
          (check (string/find flag (r :stderr)) (r :stderr)))
        # None of the refused invocations wrote a record.
        (each sub ["backlog" "decisions" "learnings"]
          (check (deep= (before sub) (dir-entries sub))
                 (string sub " changed after refused record")))
        # Valid single-title records (and --ref/--read-if on decision/learning, -- for leading dashes) still succeed.
        (def b (ok (run dir "record" "backlog" "Single quoted multi-word title" "--json")))
        (def bj (json/decode (b :stdout)))
        (check (string/has-prefix? "B-" (bj "id")))
        (def d (ok (run dir "record" "decision" "Quoted decision" "--read-if" "x" "--ref" "code.txt#thing" "--id")))
        (check (string/has-prefix? "D-" (string/trim (d :stdout))))
        (def l (ok (run dir "record" "learning" "Quoted learning" "--read-if" "x" "--ref" "code.txt#thing" "--id")))
        (check (string/has-prefix? "L-" (string/trim (l :stdout))))
        (def dash (ok (run dir "record" "learning" "--read-if" "x" "--id" "--" "--leading-dash")))
        (check (string/has-prefix? "L-" (string/trim (dash :stdout))))
        # --supersedes is for decisions only; passing it to learning or backlog fails before touching disk.
        (def bid (bj "id"))
        (def lid (string/trim (l :stdout)))
        (def after-valid (tabseq [sub :in ["backlog" "decisions" "learnings"]] sub (dir-entries sub)))
        (each [kind target] [["backlog" bid] ["learning" lid] ["backlog" ""] ["learning" ""]]
          (def r (run dir "record" kind "Replacement" "--supersedes" target))
          (check (= 2 (r :status)) (string/format "%q -> %q" [kind target] r))
          (check (= "" (r :stdout)) (r :stdout))
          (check (string/find "--supersedes is for decisions only" (r :stderr)) (r :stderr)))
        (each sub ["backlog" "decisions" "learnings"]
          (check (deep= (after-valid sub) (dir-entries sub))
                 (string sub " changed after refused non-decision --supersedes")))))))

(test "hold parks units and backlog items, manages awaiting_since, supports held parents, and note next preserves the hold reason"
  (fn []
    (with-repo
      (fn [dir]
        # 1. Unit hold: sets awaiting, awaiting_since (local calendar day), leads Next with "Hold: " while keeping existing cursor.
        (def u (new-id dir "task" "parked" "--execute"))
        (def ufile (unit-file dir "task/parked"))
        (ok (run dir "note" u "next" "Finish wiring tests"))
        (def h1 (ok (run dir "hold" u "Need owner decision on API shape")))
        (check (string/find "held (awaiting: owner)" (h1 :stdout)) (h1 :stdout))
        (def j1 (status-json dir u))
        (check (= "owner" (j1 "awaiting")) (string/format "%q" j1))
        (def first-day (j1 "awaiting_since"))
        (check (and (string? first-day) (= 10 (length first-day))) (string/format "%q" j1))
        (def next1 (get (find |(= "Next" ($ "heading")) (j1 "sections")) "text"))
        (check (= "Hold: Need owner decision on API shape\n\nFinish wiring tests" next1) (string/format "%q" next1))
        (ok (run dir "check"))

        # 2. note <unit> next preserves the leading hold reason across repeated updates.
        (def n1 (ok (run dir "note" u "next" "Review sheet at /shelf/pass1.ask.json")))
        (check (string/find "next updated (hold reason kept)" (n1 :stdout)) (n1 :stdout))
        (def next2 (get (find |(= "Next" ($ "heading")) ((status-json dir u) "sections")) "text"))
        (check (= "Hold: Need owner decision on API shape\n\nReview sheet at /shelf/pass1.ask.json" next2) (string/format "%q" next2))
        (ok (run dir "note" u "next" "Review sheet at /shelf/pass2.ask.json"))
        (def next3 (get (find |(= "Next" ($ "heading")) ((status-json dir u) "sections")) "text"))
        (check (= "Hold: Need owner decision on API shape\n\nReview sheet at /shelf/pass2.ask.json" next3) (string/format "%q" next3))
        # Repeating the hold line as line 1 does not duplicate it.
        (ok (run dir "note" u "next" "Hold: Need owner decision on API shape\n\nUpdated detail"))
        (def next4 (get (find |(= "Next" ($ "heading")) ((status-json dir u) "sections")) "text"))
        (check (= "Hold: Need owner decision on API shape\n\nUpdated detail" next4) (string/format "%q" next4))

        # 3. Holding an already-held unit again with a new reason keeps the original awaiting_since and cursor below line 1.
        (spit ufile (string/replace (string "awaiting_since: " first-day) "awaiting_since: 2026-12-01" (slurp ufile)))
        (ok (run dir "hold" u "Also need naming choice"))
        (def j2 (status-json dir u))
        (check (= "owner" (j2 "awaiting")))
        (check (= "2026-12-01" (j2 "awaiting_since")) (string/format "expected preserved awaiting_since: %q" j2))
        (def next5 (get (find |(= "Next" ($ "heading")) (j2 "sections")) "text"))
        (check (= "Hold: Also need naming choice\n\nUpdated detail" next5) (string/format "%q" next5))

        # 4. Release strips the managed Hold: line while keeping cursor text, and a later hold starts a fresh awaiting_since without stacking stale hold reasons.
        (ok (run dir "release" u))
        (def j-rel (status-json dir u))
        (check (nil? (j-rel "awaiting")))
        (check (nil? (j-rel "awaiting_since")))
        (def next-rel (get (find |(= "Next" ($ "heading")) (j-rel "sections")) "text"))
        (check (= "Updated detail" next-rel) (string/format "expected old Hold: line removed, cursor kept: %q" next-rel))
        (ok (run dir "hold" u "Second hold after release"))
        (def j3 (status-json dir u))
        (check (= "owner" (j3 "awaiting")))
        (check (= first-day (j3 "awaiting_since")) (string/format "expected fresh date %s, got %q" first-day j3))
        (def next6 (get (find |(= "Next" ($ "heading")) (j3 "sections")) "text"))
        (check (= "Hold: Second hold after release\n\nUpdated detail" next6) (string/format "%q" next6))

        # Leaf held with empty Next clears back to empty on release.
        (def empty-leaf (new-id dir "task" "empty-leaf" "--execute"))
        (ok (run dir "hold" empty-leaf "Temporary pause"))
        (ok (run dir "release" empty-leaf))
        (check (= "" (get (find |(= "Next" ($ "heading")) ((status-json dir empty-leaf) "sections")) "text")))

        # 5. Structural Markdown hold reasons (headings, fences, legacy "- TODO") stay prefixed, do not corrupt Evidence/Harvest, and survive note next.
        (def md (new-id dir "task" "md-hold" "--execute"))
        (ok (run dir "note" md "evidence" "proof stays intact"))
        (ok (run dir "note" md "harvest" "backlog: item stays intact"))
        (each tricky ["## Evidence" "```" "~~~" "- TODO"]
          (ok (run dir "hold" md tricky))
          (ok (run dir "note" md "next" "cursor below tricky reason"))
          (def jm (status-json dir md))
          (def secs (tabseq [s :in (jm "sections")] (s "heading") (s "text")))
          (check (= (string "Hold: " tricky "\n\ncursor below tricky reason") (secs "Next"))
                 (string/format "tricky %q Next: %q" tricky (secs "Next")))
          (check (string/find "proof stays intact" (secs "Evidence"))
                 (string/format "tricky %q corrupted Evidence: %q" tricky secs))
          (check (string/find "item stays intact" (secs "Harvest"))
                 (string/format "tricky %q corrupted Harvest: %q" tricky secs))
          (ok (run dir "check")))

        # 6. Non-owner hold (e.g. awaiting: ci) also preserves its reason line on note next.
        (def ci (new-id dir "task" "ci-held" "--execute"))
        (add-field (unit-file dir "task/ci-held") "awaiting: ci")
        (ok (run dir "note" ci "next" "Waiting for nightly build"))
        (ok (run dir "note" ci "next" "Check run #42"))
        (def ci-next (get (find |(= "Next" ($ "heading")) ((status-json dir ci) "sections")) "text"))
        (check (= "Waiting for nightly build\n\nCheck run #42" ci-next) (string/format "%q" ci-next))

        # 7. Backlog hold sets needs: owner, notes reason, and NEVER writes awaiting or awaiting_since.
        (def [bid bfile] (new-backlog dir "Decide storage format"))
        (def hb (ok (run dir "hold" bid "Owner picks SQLite vs TOML")))
        (check (string/find "held (needs: owner)" (hb :stdout)) (hb :stdout))
        (def btext (string (slurp bfile)))
        (check (string/find "needs: owner\n" btext) btext)
        (check (not (string/find "awaiting" btext)) btext)
        (check (string/find "- held: Owner picks SQLite vs TOML\n" btext) btext)
        (ok (run dir "check"))

        # 8. Held parent unit with open children passes check, keeps reason on note next, and clears on release.
        (def parent (new-id dir "slice" "held-parent" "--execute"))
        (new-id dir "task" "child-one" "--parent" parent "--execute")
        (ok (run dir "hold" parent "Owner approves slice scope"))
        (def jp (status-json dir parent))
        (check (= "owner" (jp "awaiting")))
        (check (= first-day (jp "awaiting_since")))
        (check (= "Hold: Owner approves slice scope" (get (find |(= "Next" ($ "heading")) (jp "sections")) "text")))
        (ok (run dir "check"))
        (ok (run dir "note" parent "next" "Review sheet linked"))
        (check (= "Hold: Owner approves slice scope\n\nReview sheet linked"
                  (get (find |(= "Next" ($ "heading")) ((status-json dir parent) "sections")) "text")))
        (ok (run dir "release" parent))
        (def jp-rel (status-json dir parent))
        (check (nil? (jp-rel "awaiting")))
        (check (nil? (jp-rel "awaiting_since")))
        (check (= "" (get (find |(= "Next" ($ "heading")) (jp-rel "sections")) "text")))
        (ok (run dir "check"))

        # 9. Refusals: missing/blank/control-only reason (exit 2), missing target (exit 4).
        (each bad [["hold"] ["hold" u] ["hold" u "   "] ["hold" u "\x01\x02"]]
          (def r (run dir ;bad))
          (check (= 2 (r :status)) (string/format "%q -> %q" bad r)))
        (check (= 4 ((run dir "hold" "U-AAAAAAAAAAAAAAAA" "why") :status)))
        (check (= 4 ((run dir "hold" "B-AAAAAAAAAAAAAAAA" "why") :status)))))))

(test "hold directive applies to units, held parents, and backlog items, supersedes across hold/release, preserves awaiting_since on re-hold, and works with trailers"
  (fn []
    (with-repo
      (fn [dir]
        (def u (new-id dir "task" "dir-unit" "--execute"))
        (def ufile (unit-file dir "task/dir-unit"))
        (def parent (new-id dir "slice" "dir-parent" "--execute"))
        (new-id dir "task" "dir-child" "--parent" parent "--execute")
        (def [bid bfile] (new-backlog dir "Dir backlog"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" "initial units")
        (def main-path (string (os/realpath dir)))
        (def O4 "O-4444444444444444")
        (def O5 "O-5555555555555555")
        (channel-home [(directive-line O1 "hold" u main-path {"reason" "Initial hold reason"})
                       (directive-line O2 "hold" u main-path {"reason" "Updated hold reason"})
                       (directive-line O3 "hold" parent main-path {"reason" "Pause parent slice"})
                       (directive-line O4 "hold" bid main-path {"reason" "Backlog needs owner"})
                       # Malformed (blank/control-only) hold directive is skipped by channel parser.
                       (directive-line O5 "hold" u main-path {"reason" "  \x01  "})]
          (fn [channel]
            (def env (directives-env dir channel))
            (def list-j (json/decode ((ok (run-with env dir "directives" "--all" "--json")) :stdout)))
            # O1 is superseded by O2; O2, O3, O4 are pending; O5 was skipped as wrong-typed.
            (def by-id (tabseq [d :in (list-j "directives")] (d "id") d))
            (check (= "superseded" (get-in by-id [O1 "state"])) (string/format "%q" by-id))
            (check (= "pending" (get-in by-id [O2 "state"])) (string/format "%q" by-id))
            (check (= "pending" (get-in by-id [O3 "state"])) (string/format "%q" by-id))
            (check (= "pending" (get-in by-id [O4 "state"])) (string/format "%q" by-id))
            (check (nil? (by-id O5)) "blank/control-only hold directive must be skipped")
            # Apply O2 to unit: sets awaiting, awaiting_since, Hold: Next lead, and owner mark; trailers prints Work + Directive.
            (ok (apply-in {:dir dir :env env} O2))
            (def ju (status-json dir u))
            (check (= "owner" (ju "awaiting")))
            (def since (ju "awaiting_since"))
            (check (and (string? since) (= 10 (length since))) (string/format "%q" ju))
            (check (= "Hold: Updated hold reason" (get (find |(= "Next" ($ "heading")) (ju "sections")) "text")))
            (check (string/find (string "owner (" O2 "): held: Updated hold reason") (slurp ufile)))
            (def tr (ok (run-with env dir "trailers")))
            (check (string/find (string "Work: " u) (tr :stdout)) (tr :stdout))
            (check (string/find (string "Directive: " O2) (tr :stdout)) (tr :stdout))
            (git-in dir "commit" "-q" "-m" (string "apply hold\n\nWork: " u "\nDirective: " O2))

            # Re-hold u via a later directive with structural Markdown reason after backdating awaiting_since:
            # keeps original date, stays prefixed, does not corrupt STATE.md, and matches trailers.
            (spit ufile (string/replace (string "awaiting_since: " since) "awaiting_since: 2026-11-15" (slurp ufile)))
            (git-in dir "add" "-A")
            (git-in dir "commit" "-q" "-m" (string "backdate\n\nWork: " u))
            (def O6 "O-6666666666666666")
            (spit channel (string "\n" (directive-line O6 "hold" u main-path {"reason" "``` ## Harvest"}) "\n") :a)
            (ok (apply-in {:dir dir :env env} O6))
            (def ju2 (status-json dir u))
            (check (= "2026-11-15" (ju2 "awaiting_since")) (string/format "directive re-hold lost date: %q" ju2))
            (check (= "Hold: ``` ## Harvest" (get (find |(= "Next" ($ "heading")) (ju2 "sections")) "text")))
            (def tr6 (ok (run-with env dir "trailers")))
            (check (string/find (string "Directive: " O6) (tr6 :stdout)) (tr6 :stdout))
            (git-in dir "commit" "-q" "-m" (string "apply re-hold\n\nWork: " u "\nDirective: " O6))

            # Cross-supersession in the shared gate group: a pending release is superseded by a later hold,
            # and a pending hold is superseded by a later release (cannot undo the newer order).
            (def O7 "O-7777777777777777")
            (def O8 "O-JJJJJJJJJJJJJJJJ")
            (def O9 "O-KKKKKKKKKKKKKKKK")
            (spit channel (string "\n"
                                  (directive-line O7 "release" u main-path {"from" "owner"}) "\n"
                                  (directive-line O8 "hold" u main-path {"reason" "Actually keep held"}) "\n") :a)
            (def gate1 (tabseq [d :in ((json/decode ((ok (run-with env dir "directives" "--all" "--json")) :stdout)) "directives")]
                         (d "id") d))
            (check (= "superseded" (get-in gate1 [O7 "state"])) (string/format "release not superseded by later hold: %q" (gate1 O7)))
            (check (string/find O8 (or (get-in gate1 [O7 "why"]) "")) (string/format "%q" (gate1 O7)))
            (check (= "pending" (get-in gate1 [O8 "state"])) (string/format "%q" (gate1 O8)))
            (check (not= 0 ((apply-in {:dir dir :env env} O7) :status)) "superseded release must refuse apply")
            (spit channel (string "\n" (directive-line O9 "release" u main-path {"from" "owner"}) "\n") :a)
            (def gate2 (tabseq [d :in ((json/decode ((ok (run-with env dir "directives" "--all" "--json")) :stdout)) "directives")]
                         (d "id") d))
            (check (= "superseded" (get-in gate2 [O8 "state"])) (string/format "hold not superseded by later release: %q" (gate2 O8)))
            (check (= "pending" (get-in gate2 [O9 "state"])) (string/format "%q" (gate2 O9)))
            (ok (apply-in {:dir dir :env env} O9))
            (def ju-rel (status-json dir u))
            (check (nil? (ju-rel "awaiting")))
            (check (= "" (get (find |(= "Next" ($ "heading")) (ju-rel "sections")) "text")))
            (git-in dir "commit" "-q" "-m" (string "apply release\n\nWork: " u "\nDirective: " O9))

            # Apply O3 to parent unit with open children: check passes!
            (ok (apply-in {:dir dir :env env} O3))
            (def jp (status-json dir parent))
            (check (= "owner" (jp "awaiting")))
            (check (string? (jp "awaiting_since")))
            (check (= "Hold: Pause parent slice" (get (find |(= "Next" ($ "heading")) (jp "sections")) "text")))
            (ok (run-with env dir "check"))
            (git-in dir "commit" "-q" "-m" (string "apply parent hold\n\nWork: " parent "\nDirective: " O3))

            # Apply O4 to backlog item: sets needs: owner, NEVER awaiting_since, single mark line in Notes.
            (ok (apply-in {:dir dir :env env} O4))
            (def btext (string (slurp bfile)))
            (check (string/find "needs: owner\n" btext) btext)
            (check (not (string/find "awaiting" btext)) btext)
            (check (string/find (string "owner (" O4 "): held: Backlog needs owner") btext) btext)
            (check (not (string/find "- held: Backlog needs owner" btext)) "apply should not duplicate note on backlog")
            (def trb (ok (run-with env dir "trailers")))
            (check (string/find (string "Directive: " O4) (trb :stdout)) (trb :stdout))
            (ok (run-with env dir "check"))))))))

(test "bind isolates linked worktrees without changing repo git config, supports clear/rebind, and preserves rescope"
  (fn []
    (with-repo
      (fn [dir]
        (def u1 (new-id dir "task" "alpha" "--execute"))
        (def u2 (new-id dir "task" "beta" "--execute"))
        (spit (string dir "/app.txt") "v1\n")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "init\n\nWork: " u1 "\nWork: " u2))
        (def config-before (string (slurp (string dir "/.git/config"))))

        # Create two linked worktrees on separate branches.
        (def wt1 (string dir "-wt1"))
        (def wt2 (string dir "-wt2"))
        (git-in dir "worktree" "add" "-q" "-b" "b1" wt1)
        (git-in dir "worktree" "add" "-q" "-b" "b2" wt2)
        (defer (do (git-in dir "worktree" "remove" "--force" wt1)
                   (git-in dir "worktree" "remove" "--force" wt2))
          # Bind wt1 by label (stored as id) and wt2 by id; main stays unbound.
          (def b1 (ok (run wt1 "bind" "task/alpha")))
          (check (string/find (string "bound worktree to " u1 " task/alpha") (b1 :stdout)) (b1 :stdout))
          (def b2 (ok (run wt2 "bind" u2)))
          (check (string/find (string "bound worktree to " u2 " task/beta") (b2 :stdout)) (b2 :stdout))
          (check (= config-before (string (slurp (string dir "/.git/config"))))
                 "bind must not modify repo-wide .git/config")

          # Each worktree sees only its own binding in bind, status, status --json, and trailers.
          (check (string/find "no unit bound" ((ok (run dir "bind")) :stdout)))
          (check (not (string/find "bound:" ((ok (run dir "status")) :stdout))))
          (check (nil? ((json/decode ((ok (run dir "status" "--json")) :stdout)) "bound")))

          (def st1 (ok (run wt1 "status")))
          (check (string/find (string "bound: " u1 " task/alpha") (st1 :stdout)) (st1 :stdout))
          (def j1 (json/decode ((ok (run wt1 "status" "--json")) :stdout)))
          (check (deep= (merge {"id" u1 "label" "task/alpha" "root" ".work" "active" true}) (j1 "bound"))
                 (string/format "%q" (j1 "bound")))

          (def st2 (ok (run wt2 "status")))
          (check (string/find (string "bound: " u2 " task/beta") (st2 :stdout)) (st2 :stdout))

          # Code-only staged change in wt1 emits u1; in wt2 emits u2; in unbound main emits nothing.
          (spit (string wt1 "/app.txt") "wt1\n")
          (git-in wt1 "add" "app.txt")
          (check (= (string "Work: " u1 "\n") ((ok (run wt1 "trailers")) :stdout)))
          (spit (string wt2 "/app.txt") "wt2\n")
          (git-in wt2 "add" "app.txt")
          (check (= (string "Work: " u2 "\n") ((ok (run wt2 "trailers")) :stdout)))
          (spit (string dir "/app.txt") "main\n")
          (git-in dir "add" "app.txt")
          (check (= "" ((ok (run dir "trailers")) :stdout)))

          # Rescoping the bound unit keeps the binding active (stored by id, not label).
          (ok (run wt1 "rescope" u1 "--name" "alpha-renamed"))
          (check (string/find (string "bound: " u1 " task/alpha-renamed") ((ok (run wt1 "status")) :stdout)))

          # Rebind wt1 to u2, then clear (and verify idempotent clear).
          (def reb (ok (run wt1 "bind" u2)))
          (check (string/find (string "replaced " u1) (reb :stdout)) (reb :stdout))
          (check (= (string "Work: " u2 "\n") ((ok (run wt1 "trailers")) :stdout)))
          (def clr (ok (run wt1 "bind" "--clear")))
          (check (string/find "worktree binding cleared" (clr :stdout)) (clr :stdout))
          (check (= "" ((ok (run wt1 "trailers")) :stdout)))
          (check (not (string/find "bound:" ((ok (run wt1 "status")) :stdout))))
          (check (string/find "no unit bound" ((ok (run wt1 "bind" "--clear")) :stdout)))
          # wt2 remained bound to u2 throughout.
          (check (= (string "Work: " u2 "\n") ((ok (run wt2 "trailers")) :stdout)))
          (check (= config-before (string (slurp (string dir "/.git/config"))))
                 "clear/rebind must not modify repo-wide .git/config"))))))

(test "bind handles branch switches, closed/deleted bound units, staged precedence, descendants, multi-unit commits, and strict check-msg"
  (fn []
    (with-repo
      (fn [dir]
        (def wave (new-id dir "wave" "top" "--execute"))
        (def slice (new-id dir "slice" "mid" "--parent" wave "--execute"))
        (def task (new-id dir "task" "leaf" "--parent" slice "--execute"))
        (def other (new-id dir "task" "other" "--execute"))
        (spit (string dir "/code.txt") "base\n")
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "seed\n\nWork: " wave))

        # 1. Staged unit files take precedence over the binding; binding adds itself only if it differs.
        (ok (run dir "bind" task))
        # Stage a less-specific unit (slice) while bound to task: staged unit comes first, bound unit second.
        (ok (run dir "note" slice "evidence" "slice check"))
        (git-in dir "add" "-A")
        (def tr-diff (ok (run dir "trailers")))
        (check (= (string "Work: " slice "\nWork: " task "\n") (tr-diff :stdout)) (tr-diff :stdout))
        # Stage the bound unit itself too: no duplicate.
        (ok (run dir "note" task "evidence" "task check"))
        (git-in dir "add" "-A")
        (def tr-both (ok (run dir "trailers")))
        (check (= (string "Work: " task "\nWork: " slice "\n") (tr-both :stdout)) (tr-both :stdout))
        (git-in dir "commit" "-q" "-m" (string "both\n\nWork: " task "\nWork: " slice))

        # 2. check-msg accepts bound unit, descendants (child & grandchild), and multi-unit commits, and rejects unrelated or missing trailers.
        (ok (run dir "bind" wave))
        (spit (string dir "/code.txt") "v2\n")
        (git-in dir "add" "code.txt")
        (def msgfile (string dir "/.git/COMMIT_EDITMSG"))
        (def strict {:env (merge (os/environ) {"DEV_PROC_STRICT" "1"})})
        (each good [(string "bound directly\n\nWork: " wave "\n")
                    (string "direct child\n\nWork: " slice "\n")
                    (string "grandchild\n\nWork: " task "\n")
                    (string "multi-unit with bound\n\nWork: " other "\nWork: " wave "\n")
                    (string "multi-unit with descendant\n\nWork: " other "\nWork: " task "\n")]
          (spit msgfile good)
          (def r (ok (run-with strict dir "check-msg" msgfile)))
          (check (= "" (r :stdout)) (string/format "unexpected warning for %q: %q" good (r :stdout))))
        # Unrelated unit alone or no trailer at all warns normally and fails under DEV_PROC_STRICT=1.
        (each bad ["no trailer\n"
                   (string "wrong unit\n\nWork: " other "\n")]
          (spit msgfile bad)
          (def w (ok (run dir "check-msg" msgfile)))
          (check (string/find (string "warn  no \"Work:\" trailer names bound unit " wave) (w :stdout)) (w :stdout))
          (def e (run-with strict dir "check-msg" msgfile))
          (check (not= 0 (e :status)) (string/format "expected strict failure for %q" bad))
          (check (string/find (string "error no \"Work:\" trailer names bound unit " wave) (e :stdout)) (e :stdout)))
        # Trailer hidden outside final block is still caught (D-4Y5Z5JYAHPZ3UWO2).
        (spit msgfile (string "hidden\n\nWork: " wave "\n\nnot a trailer paragraph\n"))
        (def hid (run-with strict dir "check-msg" msgfile))
        (check (not= 0 (hid :status)))
        (check (string/find "not read by git's trailer parser" (hid :stdout)) (hid :stdout))
        (git-in dir "reset" "-q" "HEAD" "--" "code.txt")
        (git-in dir "checkout" "-q" "--" "code.txt")

        # 3. Switching branches where the bound unit does not exist reports closed/gone and never emits stale trailers.
        (git-in dir "checkout" "-q" "-b" "feat-branch")
        (def feat (new-id dir "task" "only-on-feat" "--execute"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "add feat\n\nWork: " feat))
        (ok (run dir "bind" feat))
        (check (= (string "Work: " feat "\n") ((ok (run dir "trailers")) :stdout)))
        (git-in dir "checkout" "-q" "-")
        (def st-gone (ok (run dir "status")))
        (check (string/find (string "bound: " feat " (closed or gone") (st-gone :stdout)) (st-gone :stdout))
        (def j-gone (json/decode ((ok (run dir "status" "--json")) :stdout)))
        (check (deep= (merge {"id" feat "active" false "status" "closed or gone"}) (j-gone "bound"))
               (string/format "%q" (j-gone "bound")))
        (spit (string dir "/code.txt") "on-main\n")
        (git-in dir "add" "code.txt")
        (def tr-gone (ok (run dir "trailers")))
        (check (= "" (tr-gone :stdout)) (string "stale binding leaked trailer: " (tr-gone :stdout)))
        (check (string/find "closed or gone" (tr-gone :stderr)) (tr-gone :stderr))
        (spit msgfile (string "work on other\n\nWork: " other "\n"))
        (def cm-gone (ok (run-with strict dir "check-msg" msgfile)))
        (check (string/find "closed or gone" (cm-gone :stdout)) (cm-gone :stdout))
        (git-in dir "reset" "-q" "HEAD" "--" "code.txt")
        (git-in dir "checkout" "-q" "--" "code.txt")
        # Switching back restores the active binding.
        (git-in dir "checkout" "-q" "feat-branch")
        (check (string/find (string "bound: " feat " task/only-on-feat") ((ok (run dir "status")) :stdout)))

        # 4. Closing the bound unit: closing commit passes cleanly; after commit, status/trailers flag closed or gone.
        (ok (run dir "phase" feat "finalize"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "finalize feat\n\nWork: " feat))
        (ok (run dir "close" feat))
        (git-in dir "add" "-A")
        (def tr-close (ok (run dir "trailers")))
        (check (= (string "Work: " feat "\n") (tr-close :stdout)) (tr-close :stdout))
        (check (not (string/find "closed or gone" (tr-close :stderr))) (tr-close :stderr))
        (spit msgfile (string "close feat\n\nWork: " feat "\n"))
        (def cm-close (ok (run-with strict dir "check-msg" msgfile)))
        (check (= "" (cm-close :stdout)) (cm-close :stdout))
        (git-in dir "commit" "-q" "-m" (string "close feat\n\nWork: " feat))
        # Now closed in HEAD: status reports closed or gone, trailers does not emit feat.
        (check (string/find (string "bound: " feat " (closed or gone") ((ok (run dir "status")) :stdout)))
        (def tr-after (ok (run dir "trailers")))
        (check (= "" (tr-after :stdout)) (tr-after :stdout))
        (check (string/find "closed or gone" (tr-after :stderr)) (tr-after :stderr))

        # 5. Manually deleted bound unit on disk also shows closed or gone and is not emitted.
        (ok (run dir "bind" other))
        (sh/rm (string dir "/.work/task/" other "-other"))
        (check (string/find (string "bound: " other " (closed or gone") ((ok (run dir "status")) :stdout)))
        (check (= "" ((ok (run dir "trailers")) :stdout)))))))

(test "bind refuses out-of-band roots, closed units, bad arguments, and non-git directories (D-6RKLCVKL6N2QK75E)"
  (fn []
    (with-repo
      (fn [dir]
        (def team-u (new-id dir "task" "team-one" "--execute"))
        (def [bid _] (new-backlog dir "Not a unit"))
        # Closed / nonexistent unit exits 4; malformed / backlog / bad flags exit 2.
        (check (= 4 ((run dir "bind" "U-AAAAAAAAAAAAAAAA") :status)))
        (check (= 4 ((run dir "bind" "task/does-not-exist") :status)))
        (each bad [["bind" bid] ["bind" "not-a-unit"] ["bind" team-u "extra"] ["bind" "--clear" team-u]]
          (def r (run dir ;bad))
          (check (= 2 (r :status)) (string/format "%q -> %q" bad r)))

        # Out-of-band root via dev-proc.root is refused; private ids never leak into trailers.
        (def oob (tmp-dir))
        (defer (sh/rm oob)
          (def priv-root (string oob "/.mine"))
          (git-in dir "config" "dev-proc.root" priv-root)
          (ok (run dir "init"))
          (def priv-u (string/trim ((ok (run dir "new" "task" "secret" "--owner" "BR" "--criterion" "done" "--execute" "--id")) :stdout)))
          (def r1 (run dir "bind" priv-u))
          (check (= 2 (r1 :status)) (string/format "%q" r1))
          (check (string/find "out-of-band" (r1 :stderr)) (r1 :stderr))
          # Also refused via explicit --root outside the repo.
          (def r2 (run dir "bind" priv-u "--root" priv-root))
          (check (= 2 (r2 :status)) (string/format "%q" r2))
          # Even if someone hand-writes a private id into dev-proc-bind, trailers never emits it and status marks it gone.
          (spit (string dir "/.git/dev-proc-bind") (string priv-u "\n"))
          (def tr (ok (run dir "trailers")))
          (check (= "" (tr :stdout)) (string "private id leaked: " (tr :stdout)))
          (check (string/find "closed or gone" ((ok (run dir "status")) :stdout)))
          # Git-ignored root inside the repo is also refused.
          (spit (string dir "/.git/info/exclude") ".private/\n")
          (ok (run dir "init" "--root" (string dir "/.private")))
          (def ign-u (string/trim ((ok (run dir "new" "task" "ign" "--owner" "BR" "--criterion" "done" "--execute" "--id" "--root" (string dir "/.private"))) :stdout)))
          (def r3 (run dir "bind" ign-u "--root" (string dir "/.private")))
          (check (= 2 (r3 :status)) (string/format "%q" r3))
          (check (string/find "out-of-band" (r3 :stderr)) (r3 :stderr)))

        # Outside a git repo: bind refuses (needs a git repository).
        (def loose (tmp-dir))
        (defer (sh/rm loose)
          (ok (run loose "init"))
          (def lu (string/trim ((ok (run loose "new" "task" "loose" "--owner" "BR" "--criterion" "done" "--execute" "--id")) :stdout)))
          (def rl (run loose "bind" lu))
          (check (= 2 (rl :status)) (string/format "%q" rl))
          (check (string/find "needs a git repository" (rl :stderr)) (rl :stderr)))))))

(test "bind blocks symlink-aliased dev-proc.root, validates malformed/deleted STATE.md, resolves staged deleted descendants, and handles multi-root/incomplete scans"
  (fn []
    (with-repo
      (fn [dir]
        # 1. Symlinked parent alias for an in-repo non-ignored dev-proc.root stays out-of-band (High regression).
        (def sub (string dir "/sub"))
        (os/mkdir sub)
        (ok (run dir "init" "sub"))
        (def sub-u (string/trim ((ok (run dir "new" "task" "priv-in-sub" "--owner" "BR" "--criterion" "done" "--execute" "--id" "--root" (string sub "/.work"))) :stdout)))
        (def alias-parent (tmp-dir))
        (defer (sh/rm alias-parent)
          (def alias-repo (string alias-parent "/repo-link"))
          (os/symlink dir alias-repo)
          (git-in dir "config" "dev-proc.root" (string alias-repo "/sub/.work"))
          # Even with explicit --root sub/.work, bind must refuse it as out-of-band, and trailers must never emit it.
          (def r-alias (run dir "bind" sub-u "--root" (string sub "/.work")))
          (check (= 2 (r-alias :status)) (string/format "symlink-aliased oob bind succeeded: %q" r-alias))
          (check (string/find "out-of-band" (r-alias :stderr)) (r-alias :stderr))
          (spit (string dir "/.git/dev-proc-bind") (string sub-u "\n"))
          (check (= "" ((ok (run dir "trailers")) :stdout)) "symlink-aliased oob leaked into trailers")
          (check (string/find "closed or gone" ((ok (run dir "status")) :stdout)))
          (git-in dir "config" "--unset" "dev-proc.root")
          (ok (run dir "bind" "--clear")))

        # 2. Malformed unit dir and missing STATE.md (with leftover DESIGN.md) are never active (Medium regression).
        (def wave (new-id dir "wave" "top" "--execute"))
        (def slice (new-id dir "slice" "mid" "--parent" wave "--execute"))
        (def task (new-id dir "task" "leaf" "--parent" slice "--execute"))
        (def extra (new-id dir "task" "with-design" "--with" "design" "--execute"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "seed tree\n\nWork: " wave))

        (ok (run dir "bind" extra))
        # Malformed dir task/bad and bare-id dir task/U-AAAAAAAAAAAAAAAA (missing -<name>) refuse bind and never resolve active.
        (each bad-dir ["bad" "U-AAAAAAAAAAAAAAAA"]
          (os/mkdir (string dir "/.work/task/" bad-dir))
          (spit (string dir "/.work/task/" bad-dir "/STATE.md") "---\nphase: execute\nowner: [BR]\ncreated: 2026-12-21\nsuccess_criteria: [done]\n---\n# task/bad\n")
          (def r-bad (run dir "bind" (string "task/" bad-dir)))
          (check (= 2 (r-bad :status)) (string/format "malformed dir %s bound: %q" bad-dir r-bad))
          (check (string/find (string "bound: " extra) ((ok (run dir "bind")) :stdout)) "previous binding must stay intact")
          (sh/rm (string dir "/.work/task/" bad-dir)))
        # Even if a bare-id dir exists alongside a hand-written binding, resolve-binding never treats it as active.
        (os/mkdir (string dir "/.work/task/U-AAAAAAAAAAAAAAAA"))
        (spit (string dir "/.work/task/U-AAAAAAAAAAAAAAAA/STATE.md") "---\nphase: execute\nowner: [BR]\ncreated: 2026-12-21\nsuccess_criteria: [done]\n---\n# task/bad\n")
        (spit (string dir "/.git/dev-proc-bind") "U-AAAAAAAAAAAAAAAA\n")
        (check (string/find "closed or gone" ((ok (run dir "status")) :stdout)))
        (check (= "" ((ok (run dir "trailers")) :stdout)))
        (sh/rm (string dir "/.work/task/U-AAAAAAAAAAAAAAAA"))
        (ok (run dir "bind" extra))

        # Symlinked (unreadable) STATE.md on the bound unit reports status unknown, not closed or gone.
        (def extra-state (string dir "/.work/task/" extra "-with-design/STATE.md"))
        (def saved-state (string dir "/saved-extra-state.md"))
        (os/rename extra-state saved-state)
        (os/symlink saved-state extra-state)
        (def st-sym (ok (run dir "status")))
        (check (string/find (string "bound: " extra " (status unknown:") (st-sym :stdout)) (st-sym :stdout))
        (check (not (string/find "closed or gone" (st-sym :stdout))) (st-sym :stdout))
        (os/rm extra-state)
        (os/rename saved-state extra-state)

        # Deleting STATE.md while leaving DESIGN.md makes the binding closed/gone immediately.
        (os/rm extra-state)
        (check (string/find (string "bound: " extra " (closed or gone") ((ok (run dir "status")) :stdout)))
        (check (= "" ((ok (run dir "trailers")) :stdout)) "leftover DESIGN.md must not keep binding active")
        (git-in dir "checkout" "-q" "--" ".work")

        # 3. Staged deleted descendants of a bound parent pass check-msg under DEV_PROC_STRICT=1 (single & multi-level).
        (ok (run dir "bind" wave))
        (ok (run dir "phase" task "finalize"))
        (ok (run dir "phase" slice "finalize" "--force" "--reason" "test multi-level close"))
        (git-in dir "add" "-A")
        (git-in dir "commit" "-q" "-m" (string "prep finalize\n\nWork: " task "\nWork: " slice))
        # Close leaf task first and stage deletion: check-msg naming only task must pass strict mode!
        (ok (run dir "close" task))
        (git-in dir "add" "-A")
        (def msgfile (string dir "/.git/COMMIT_EDITMSG"))
        (def strict {:env (merge (os/environ) {"DEV_PROC_STRICT" "1"})})
        (spit msgfile (string "close leaf\n\nWork: " task "\n"))
        (def cm-leaf (ok (run-with strict dir "check-msg" msgfile)))
        (check (= "" (cm-leaf :stdout)) (cm-leaf :stdout))
        # Also close parent slice in the same commit (multi-level close): task -> slice -> wave via HEAD!
        (ok (run dir "close" slice))
        (git-in dir "add" "-A")
        (def cm-multi (ok (run-with strict dir "check-msg" msgfile)))
        (check (= "" (cm-multi :stdout)) (cm-multi :stdout))
        (git-in dir "commit" "-q" "-m" (string "close both\n\nWork: " task "\nWork: " slice))

        # 4. Multi-root status resolves binding in root B without reloading root A, and incomplete scans report unknown (not closed/gone).
        (ok (run dir "bind" sub-u "--root" (string sub "/.work")))
        (def st-cross (ok (run dir "status")))
        (check (string/find (string "bound: " sub-u " task/priv-in-sub (in sub/.work)") (st-cross :stdout)) (st-cross :stdout))
        (def j-cross (json/decode ((ok (run dir "status" "--json")) :stdout)))
        (check (deep= (merge {"id" sub-u "label" "task/priv-in-sub" "root" "sub/.work" "active" true}) (j-cross "bound"))
               (string/format "%q" (j-cross "bound")))
        # Make sub/.work/task a symlink so scanning sub/.work is incomplete: status must report unknown, not closed/gone!
        (def saved-task (string dir "/sub-task-backup"))
        (os/rename (string sub "/.work/task") saved-task)
        (os/symlink saved-task (string sub "/.work/task"))
        (defer (do (os/rm (string sub "/.work/task")) (os/rename saved-task (string sub "/.work/task")))
          (def st-unk (ok (run dir "status")))
          (check (string/find (string "bound: " sub-u " (status unknown:") (st-unk :stdout)) (st-unk :stdout))
          (check (not (string/find "closed or gone" (st-unk :stdout))) (st-unk :stdout))
          (def j-unk (json/decode ((ok (run dir "status" "--json")) :stdout)))
          (check (= "unknown" (get-in j-unk ["bound" "status"])) (string/format "%q" (j-unk "bound")))
          (check (= :null (get-in j-unk ["bound" "active"] :missing)) (string/format "%q" (j-unk "bound")))
          (def tr-unk (ok (run dir "trailers")))
          (check (= "" (tr-unk :stdout)) (tr-unk :stdout))
          (check (string/find "could not scan all team work dirs" (tr-unk :stderr)) (tr-unk :stderr)))))))

(test "phase finalize warns on empty or template Evidence on delivery, silent with real Evidence or --scrap"
  (fn []
    (with-repo
      (fn [dir]
        (def id (string/trim ((ok (run dir "new" "task" "ev-check" "--owner" "BR" "--criterion" "tests pass" "--execute" "--id")) :stdout)))
        (def st-path (string dir "/.work/task/" id "-ev-check/STATE.md"))

        # 1. Default template (HTML comment only) warns on delivery finalize, still exits 0.
        (def w1 (ok (run dir "phase" id "finalize")))
        (check (string/find "## Evidence is empty or still template text" (w1 :stderr)) (w1 :stderr))
        (check (string/find "--scrap" (w1 :stderr)) (w1 :stderr))

        # 2. Already in finalize is a no-op and emits no warning.
        (def again (ok (run dir "phase" id "finalize")))
        (check (= "" (again :stderr)) (again :stderr))

        # 3. Blank ## Evidence (comment deleted) warns on delivery finalize.
        (ok (run dir "phase" id "execute"))
        (spit st-path (string/replace "<!-- Proof against success_criteria: test runs, commits, measurements. -->" "" (string (slurp st-path))))
        (def w2 (ok (run dir "phase" id "finalize")))
        (check (string/find "## Evidence is empty or still template text" (w2 :stderr)) (w2 :stderr))

        # 4. Placeholder lines (- TODO, TODO: ..., -) warn on delivery finalize.
        (ok (run dir "phase" id "execute"))
        (spit st-path (string/replace "## Evidence\n" "## Evidence\n- TODO\nTODO: fill in later\n-\n" (string (slurp st-path))))
        (def w3 (ok (run dir "phase" id "finalize")))
        (check (string/find "## Evidence is empty or still template text" (w3 :stderr)) (w3 :stderr))

        # 4b. Multiline HTML comment containing a `## ` heading inside ## Evidence still counts as empty.
        (ok (run dir "phase" id "execute"))
        (def before-comment (string (slurp st-path)))
        (spit st-path (string/replace "## Evidence\n- TODO\nTODO: fill in later\n-\n"
                                      "## Evidence\n<!--\n## Example\n- fake evidence inside comment\n-->\n"
                                      before-comment))
        (def w4 (ok (run dir "phase" id "finalize")))
        (check (string/find "## Evidence is empty or still template text" (w4 :stderr)) (w4 :stderr))
        (spit st-path before-comment)

        # 5. --scrap suppresses the empty-Evidence warning on finalize.
        (ok (run dir "phase" id "execute"))
        (def sc (ok (run dir "phase" id "finalize" "--scrap")))
        (check (= "" (sc :stderr)) (sc :stderr))

        # 6. --scrap is refused for non-finalize phases (exit 2).
        (each bad-to ["initialize" "execute"]
          (def bad (run dir "phase" id bad-to "--scrap"))
          (check (= 2 (bad :status)) (string/format "%q" bad))
          (check (string/find "--scrap is only for phase finalize" (bad :stderr)) (bad :stderr)))

        # 7. Forced finalize without --scrap still warns; with --scrap it stays quiet.
        (def u2 (string/trim ((ok (run dir "new" "task" "ev-forced" "--id")) :stdout)))
        (def wf (ok (run dir "phase" u2 "finalize" "--force" "--reason" "early delivery")))
        (check (string/find "## Evidence is empty or still template text" (wf :stderr)) (wf :stderr))
        (ok (run dir "phase" u2 "initialize"))
        (def wfs (ok (run dir "phase" u2 "finalize" "--force" "--reason" "duplicate unit" "--scrap")))
        (check (= "" (wfs :stderr)) (wfs :stderr))

        # 8. Real Evidence (including lines mentioning TODO as normal prose) produces no warning.
        (ok (run dir "phase" id "execute"))
        (ok (run dir "note" id "evidence" "Fixed TODO parser handling; 42/42 tests pass"))
        (def clean-fin (ok (run dir "phase" id "finalize")))
        (check (= "" (clean-fin :stderr)) (clean-fin :stderr))))))

(defn- git-out [dir & args]
  (def p (os/spawn ["git" "-C" dir ;args] :p {:out :pipe :err :pipe}))
  (def [o e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  (check (= 0 (os/proc-wait p)) (string "git " (string/join args " ") " failed: " e))
  (string/trim (string (or o ""))))

(defn- git-dated [dir ts & args]
  (def env (merge (table/clone (os/environ))
                  {"GIT_AUTHOR_DATE" ts "GIT_COMMITTER_DATE" ts}))
  (def p (os/spawn ["git" "-C" dir ;args] :pe (merge env {:out :pipe :err :pipe})))
  (def [_ e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  (check (= 0 (os/proc-wait p)) (string "git " (string/join args " ") " failed: " e)))

(test "log --since-state audits Work: commits since STATE.md last changed across rescopes and merges"
  (fn []
    (with-repo
      (fn [dir]
        (def u (string/trim ((ok (run dir "new" "task" "alpha" "--owner" "BR" "--criterion" "works" "--with" "design" "--execute" "--id")) :stdout)))
        (def other (string/trim ((ok (run dir "new" "task" "beta" "--owner" "BR" "--criterion" "other" "--execute" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-01T10:00:00Z" "commit" "-q" "-m" (string "open units\n\nWork: " u "\nWork: " other))
        (def c1 (git-out dir "rev-parse" "HEAD"))

        # Immediately after STATE.md commit: 0 lag.
        (def j0 (json/decode ((ok (run dir "log" "task/alpha" "--since-state" "--json")) :stdout)))
        (check (= "ok" (j0 "status")) (string/format "%q" j0))
        (check (= u (j0 "unit")))
        (check (= c1 (get-in j0 ["state_commit" "sha"])) (string/format "%q" j0))
        (check (= 0 (j0 "total")))
        (check (deep= @[] (j0 "commits")))
        (def h0 (ok (run dir "log" u "--since-state")))
        (check (string/find (string "no Work: commits for " u " since STATE.md last changed in") (h0 :stdout)) (h0 :stdout))

        # Add Work: commits (code-only, DESIGN.md only, unrelated unit, prose-only mention, multi-unit).
        (spit (string dir "/a.txt") "1\n")
        (git-in dir "add" "a.txt")
        (git-dated dir "2026-11-02T10:00:00Z" "commit" "-q" "-m" (string "code step 1\n\nWork: " u))
        (spit (string dir "/.work/task/" u "-alpha/DESIGN.md") "# design updated\n")
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-03T10:00:00Z" "commit" "-q" "-m" (string "update design only\n\nWork: " u))
        (spit (string dir "/b.txt") "other\n")
        (git-in dir "add" "b.txt")
        (git-dated dir "2026-11-04T10:00:00Z" "commit" "-q" "-m" (string "other unit commit\n\nWork: " other))
        (spit (string dir "/c.txt") "prose\n")
        (git-in dir "add" "c.txt")
        (git-dated dir "2026-11-05T10:00:00Z" "commit" "-q" "-m" (string "mentions " u " in prose only"))
        (spit (string dir "/d.txt") "multi\n")
        (git-in dir "add" "d.txt")
        (git-dated dir "2026-11-06T10:00:00Z" "commit" "-q" "-m" (string "multi-unit step\n\nWork: " other "\nWork: " u))

        (def j3 (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j3 "status")))
        (check (= 3 (j3 "total")) (string/format "%q" j3))
        (check (deep= @["multi-unit step" "update design only" "code step 1"] (map |($ "subject") (j3 "commits")))
               (string/format "%q" (j3 "commits")))
        (check (deep= @["2026-11-06" "2026-11-03" "2026-11-02"] (map |($ "date") (j3 "commits")))
               (string/format "%q" (j3 "commits")))
        # --limit keeps total accurate and slices commits
        (def jlim (json/decode ((ok (run dir "log" u "--since-state" "--limit" "2" "--json")) :stdout)))
        (check (= 3 (jlim "total")))
        (check (deep= @["multi-unit step" "update design only"] (map |($ "subject") (jlim "commits"))))
        (def hlim (ok (run dir "log" u "--since-state" "--limit" "2")))
        (check (string/find "3 Work: commit(s) for " (hlim :stdout)) (hlim :stdout))
        (check (string/find "(showing 2):" (hlim :stdout)) (hlim :stdout))
        (check (string/find "2026-11-06  multi-unit step" (hlim :stdout)) (hlim :stdout))
        (check (not (string/find "code step 1" (hlim :stdout))) (hlim :stdout))

        # Rescope updates STATE.md path and resets lag to 0.
        (ok (run dir "rescope" u "--type" "slice" "--name" "alpha-big"))
        (git-in dir "add" "-A" ".work")
        (git-dated dir "2026-11-07T10:00:00Z" "commit" "-q" "-m" (string "rescope alpha\n\nWork: " u))
        (def c-rescope (git-out dir "rev-parse" "HEAD"))
        (def j-after-rescope (json/decode ((ok (run dir "log" "slice/alpha-big" "--since-state" "--json")) :stdout)))
        (check (= 0 (j-after-rescope "total")) (string/format "%q" j-after-rescope))
        (check (= c-rescope (get-in j-after-rescope ["state_commit" "sha"])))

        # Side branch with a Work: commit merged after a STATE.md update on main is still reported
        # because the STATE.md commit predated the side branch's commit.
        (git-in dir "checkout" "-q" "-b" "side")
        (spit (string dir "/side.txt") "side work\n")
        (git-in dir "add" "side.txt")
        (git-dated dir "2026-11-08T10:00:00Z" "commit" "-q" "-m" (string "side branch work\n\nWork: " u))
        (git-in dir "checkout" "-q" "-")
        (ok (run dir "note" u "evidence" "main proof"))
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-09T10:00:00Z" "commit" "-q" "-m" (string "record main evidence\n\nWork: " u))
        (def c-main-ev (git-out dir "rev-parse" "HEAD"))
        (git-dated dir "2026-11-10T10:00:00Z" "merge" "-q" "--no-ff" "side" "-m" "merge side")
        (def j-merge (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j-merge "status")))
        (check (= c-main-ev (get-in j-merge ["state_commit" "sha"])) (string/format "%q" j-merge))
        (check (= 1 (j-merge "total")) (string/format "%q" j-merge))
        (check (deep= @["side branch work"] (map |($ "subject") (j-merge "commits"))))

        # Editing STATE.md after the merge absorbs the merged branch and resets lag to 0.
        (ok (run dir "note" u "evidence" "side proof included"))
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-11T10:00:00Z" "commit" "-q" "-m" (string "update state after merge\n\nWork: " u))
        (def j-reset (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= 0 (j-reset "total")) (string/format "%q" j-reset))

        # Two-sided STATE.md merge (both branches touch different sections, merged cleanly):
        # the merge commit itself differs from both parents and becomes the new state_commit.
        (git-in dir "checkout" "-q" "-b" "state-branch")
        (ok (run dir "note" u "next" "from branch"))
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-12T10:00:00Z" "commit" "-q" "-m" (string "branch next\n\nWork: " u))
        (git-in dir "checkout" "-q" "-")
        (ok (run dir "note" u "evidence" "more proof on main"))
        (git-in dir "add" ".work")
        (git-dated dir "2026-11-13T10:00:00Z" "commit" "-q" "-m" (string "main evidence\n\nWork: " u))
        (git-dated dir "2026-11-14T10:00:00Z" "merge" "-q" "--no-ff" "state-branch" "-m" "merge two-sided state")
        (def c-both (git-out dir "rev-parse" "HEAD"))
        (def j-both (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= c-both (get-in j-both ["state_commit" "sha"])) (string/format "%q" j-both))
        (check (= 0 (j-both "total")) (string/format "%q" j-both))

        # Closed unit by id works too.
        (ok (run dir "phase" u "finalize"))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "finalize\n\nWork: " u))
        (ok (run dir "close" u))
        (git-in dir "add" "-A" ".work")
        (git-in dir "commit" "-q" "-m" (string "close\n\nWork: " u))
        (def j-closed (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j-closed "status")))
        (check (= 0 (j-closed "total")))
        (spit (string dir "/followup.txt") "late\n")
        (git-in dir "add" "followup.txt")
        (git-in dir "commit" "-q" "-m" (string "post-close tweak\n\nWork: " u))
        (def j-post (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= 1 (j-post "total")))
        (check (deep= @["post-close tweak"] (map |($ "subject") (j-post "commits"))))

        # --since and --since-state together is a usage error (exit 2), and completion suggests --since-state.
        (def conflict (run dir "log" u "--since" "2026-11-01" "--since-state"))
        (check (= 2 (conflict :status)) (string/format "%q" conflict))
        (check (index-of "--since-state" (values-of dir "log" "--")))

        # Inherited GIT_LITERAL_PATHSPECS=1 must not break --since-state or return false no-history.
        (def lit-opts {:env (merge (table/clone (os/environ)) {"GIT_LITERAL_PATHSPECS" "1"})})
        (def j-lit (json/decode ((ok (run-with lit-opts dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j-lit "status")) (string/format "%q" j-lit))
        (check (= 1 (j-lit "total")) (string/format "%q" j-lit))

        # Discarded branch STATE.md (`-s ours` merge) must NOT reset the frontier or hide branch Work: commits.
        (def ours-u (string/trim ((ok (run dir "new" "task" "ours-case" "--owner" "BR" "--criterion" "ok" "--execute" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "open ours-case\n\nWork: " ours-u))
        (def c-ours-base (git-out dir "rev-parse" "HEAD"))
        (git-in dir "checkout" "-q" "-b" "discarded-state")
        (spit (string dir "/ours-code.txt") "work\n")
        (git-in dir "add" "ours-code.txt")
        (git-in dir "commit" "-q" "-m" (string "branch code before state\n\nWork: " ours-u))
        (ok (run dir "note" ours-u "evidence" "discarded branch state"))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "branch state edit\n\nWork: " ours-u))
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "-q" "-s" "ours" "discarded-state" "-m" "merge discarded-state ours")
        (def j-ours (json/decode ((ok (run dir "log" ours-u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j-ours "status")) (string/format "%q" j-ours))
        (check (= c-ours-base (get-in j-ours ["state_commit" "sha"])) (string/format "%q" j-ours))
        (check (= 2 (j-ours "total")) (string/format "%q" j-ours))
        (check (some |(= ($ "subject") "branch code before state") (j-ours "commits")) (string/format "%q" j-ours))

        # Unit created and closed on a merged side branch is still found (and creation discarded by -s ours is no-history).
        (git-in dir "checkout" "-q" "-b" "closed-on-br")
        (def cb-u (string/trim ((ok (run dir "new" "task" "branch-closed" "--owner" "BR" "--criterion" "ok" "--execute" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "open branch-closed\n\nWork: " cb-u))
        (ok (run dir "note" cb-u "evidence" "done on branch"))
        (ok (run dir "phase" cb-u "finalize"))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "finalize branch-closed\n\nWork: " cb-u))
        (ok (run dir "close" cb-u))
        (git-in dir "add" "-A" ".work")
        (git-in dir "commit" "-q" "-m" (string "close branch-closed\n\nWork: " cb-u))
        (def c-cb-close (git-out dir "rev-parse" "HEAD"))
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "-q" "--no-ff" "closed-on-br" "-m" "merge branch-closed")
        (def j-cb (json/decode ((ok (run dir "log" cb-u "--since-state" "--json")) :stdout)))
        (check (= "ok" (j-cb "status")) (string/format "%q" j-cb))
        (check (= c-cb-close (get-in j-cb ["state_commit" "sha"])) (string/format "%q" j-cb))
        (check (= 0 (j-cb "total")) (string/format "%q" j-cb))

        (git-in dir "checkout" "-q" "-b" "dropped-new")
        (def drop-u (string/trim ((ok (run dir "new" "task" "dropped-u" "--owner" "BR" "--criterion" "ok" "--execute" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "open dropped-u\n\nWork: " drop-u))
        (git-in dir "checkout" "-q" "-")
        (git-in dir "merge" "-q" "-s" "ours" "dropped-new" "-m" "discard dropped-new")
        (def j-drop (json/decode ((ok (run dir "log" drop-u "--since-state" "--json")) :stdout)))
        (check (= "no-history" (j-drop "status")) (string/format "%q" j-drop))))))

(test "log --since-state distinguishes no-history and incomplete-history (no-git, unborn, uncommitted, shallow, grafted)"
  (fn []
    # 1. Outside a git repo -> no-history (exit 0)
    (def loose (tmp-dir))
    (defer (sh/rm loose)
      (ok (run loose "init"))
      (def u (string/trim ((ok (run loose "new" "task" "loose" "--id")) :stdout)))
      (def h (ok (run loose "log" u "--since-state")))
      (check (string/find (string "no history for " u) (h :stdout)) (h :stdout))
      (def j (json/decode ((ok (run loose "log" u "--since-state" "--json")) :stdout)))
      (check (= "no-history" (j "status")) (string/format "%q" j))
      (check (= :null (j "state_commit"))))

    # 2. Unborn HEAD (git init, 0 commits) -> no-history (exit 0)
    (def unborn (tmp-dir))
    (defer (sh/rm unborn)
      (git-in unborn "init" "-q")
      (ok (run unborn "init"))
      (def u (string/trim ((ok (run unborn "new" "task" "unborn" "--id")) :stdout)))
      (def j (json/decode ((ok (run unborn "log" u "--since-state" "--json")) :stdout)))
      (check (= "no-history" (j "status")) (string/format "%q" j))
      (check (string/find "no commits yet" (j "reason")) (string/format "%q" j)))

    # 3. Git-ignored work dir -> no-history (exit 0)
    (def ign (tmp-dir))
    (defer (sh/rm ign)
      (git-in ign "init" "-q")
      (git-in ign "config" "user.name" "Test")
      (git-in ign "config" "user.email" "test@example.com")
      (spit (string ign "/.gitignore") ".work/\n")
      (git-in ign "add" ".gitignore")
      (git-in ign "commit" "-q" "-m" "ignore work")
      (ok (run ign "init"))
      (def u (string/trim ((ok (run ign "new" "task" "ignored" "--id")) :stdout)))
      (def j (json/decode ((ok (run ign "log" u "--since-state" "--json")) :stdout)))
      (check (= "no-history" (j "status")) (string/format "%q" j)))

    # 4. Complete repo, uncommitted unit -> no-history (exit 0); refused repo -> nonzero
    (with-repo
      (fn [dir]
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" "baseline")
        (def u (string/trim ((ok (run dir "new" "task" "uncommitted" "--id")) :stdout)))
        (def j (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "no-history" (j "status")) (string/format "%q" j))
        (check (string/find "has not been committed" (j "reason")) (string/format "%q" j))))

    (def broken (tmp-dir))
    (defer (sh/rm broken)
      (spit (string broken "/.git") "gitdir: /nonexistent-dev-proc-audit-gitdir\n")
      (ok (run broken "init" "--root" (string broken "/.work")))
      (def u (string/trim ((ok (run broken "new" "task" "refused" "--root" (string broken "/.work") "--id")) :stdout)))
      (def r (run broken "log" u "--since-state" "--root" (string broken "/.work")))
      (check (not= 0 (r :status)) (string/format "%q" r)))

    # 5. Shallow clone cases
    (def box (tmp-dir))
    (defer (sh/rm box)
      (def origin (string box "/origin"))
      (os/mkdir origin)
      (git-in origin "init" "-q")
      (git-in origin "config" "user.name" "Test")
      (git-in origin "config" "user.email" "test@example.com")
      (ok (run origin "init"))
      (def old-u (string/trim ((ok (run origin "new" "task" "old" "--owner" "BR" "--criterion" "done" "--execute" "--id")) :stdout)))
      (def gone-u (string/trim ((ok (run origin "new" "task" "gone" "--owner" "BR" "--criterion" "done" "--execute" "--id")) :stdout)))
      (git-in origin "add" ".work")
      (git-in origin "commit" "-q" "-m" (string "open both\n\nWork: " old-u "\nWork: " gone-u))
      # Close gone-u before the shallow window
      (ok (run origin "note" gone-u "evidence" "proof"))
      (ok (run origin "phase" gone-u "finalize"))
      (git-in origin "add" ".work")
      (git-in origin "commit" "-q" "-m" (string "fin gone\n\nWork: " gone-u))
      (ok (run origin "close" gone-u))
      (git-in origin "add" "-A" ".work")
      (git-in origin "commit" "-q" "-m" (string "close gone\n\nWork: " gone-u))
      # Two code commits on old-u without touching STATE.md
      (spit (string origin "/f1.txt") "1\n")
      (git-in origin "add" "f1.txt")
      (git-in origin "commit" "-q" "-m" (string "old step 1\n\nWork: " old-u))
      (spit (string origin "/f2.txt") "2\n")
      (git-in origin "add" "f2.txt")
      (git-in origin "commit" "-q" "-m" (string "old step 2\n\nWork: " old-u))

      (def shallow (string box "/shallow"))
      (git-in box "clone" "-q" "--depth" "2" (string "file://" origin) shallow)
      (git-in shallow "config" "user.name" "Test")
      (git-in shallow "config" "user.email" "test@example.com")

      # 5a. old-u's STATE.md was modified before the shallow cut (so shallow boundary falsely shows it added) -> incomplete-history
      (def j-old (json/decode ((ok (run shallow "log" old-u "--since-state" "--json")) :stdout)))
      (check (= "incomplete-history" (j-old "status")) (string/format "%q" j-old))
      (check (= :null (j-old "state_commit")))
      (def h-old (ok (run shallow "log" old-u "--since-state")))
      (check (string/find (string "incomplete history for " old-u) (h-old :stdout)) (h-old :stdout))

      # 5b. gone-u is absent from the shallow window entirely -> incomplete-history (not no-history!)
      (def j-gone (json/decode ((ok (run shallow "log" gone-u "--since-state" "--json")) :stdout)))
      (check (= "incomplete-history" (j-gone "status")) (string/format "%q" j-gone))

      # 5c. Updating STATE.md strictly above the shallow boundary + 1 Work: commit -> ok!
      (def shallow-tip (git-out shallow "rev-parse" "HEAD"))
      (ok (run shallow "note" old-u "evidence" "caught up in shallow"))
      (git-in shallow "add" ".work")
      (git-in shallow "commit" "-q" "-m" (string "sync state\n\nWork: " old-u))
      (def sync-sha (git-out shallow "rev-parse" "HEAD"))
      (spit (string shallow "/f3.txt") "3\n")
      (git-in shallow "add" "f3.txt")
      (git-in shallow "commit" "-q" "-m" (string "after sync\n\nWork: " old-u))
      (def j-sync (json/decode ((ok (run shallow "log" old-u "--since-state" "--json")) :stdout)))
      (check (= "ok" (j-sync "status")) (string/format "%q" j-sync))
      (check (= sync-sha (get-in j-sync ["state_commit" "sha"])))
      (check (= 1 (j-sync "total")))
      (check (deep= @["after sync"] (map |($ "subject") (j-sync "commits"))))

      # 5d. Merging a side branch forked below sync-sha in a shallow repo -> incomplete-history
      (git-in shallow "checkout" "-q" "-b" "shallow-side" shallow-tip)
      (spit (string shallow "/side.txt") "s\n")
      (git-in shallow "add" "side.txt")
      (git-in shallow "commit" "-q" "-m" (string "side in shallow\n\nWork: " old-u))
      (git-in shallow "checkout" "-q" "-")
      (git-in shallow "merge" "-q" "--no-ff" "shallow-side" "-m" "merge shallow side")
      (def j-side (json/decode ((ok (run shallow "log" old-u "--since-state" "--json")) :stdout)))
      (check (= "incomplete-history" (j-side "status")) (string/format "%q" j-side)))

    # 6. Grafted repo (info/grafts)
    (with-repo
      (fn [dir]
        (def u (string/trim ((ok (run dir "new" "task" "grafted" "--owner" "BR" "--criterion" "ok" "--execute" "--id")) :stdout)))
        (git-in dir "add" ".work")
        (git-in dir "commit" "-q" "-m" (string "open\n\nWork: " u))
        (def c-open (git-out dir "rev-parse" "HEAD"))
        (spit (string dir "/g.txt") "1\n")
        (git-in dir "add" "g.txt")
        (git-in dir "commit" "-q" "-m" (string "step\n\nWork: " u))
        (def c-step (git-out dir "rev-parse" "HEAD"))
        (def grafts-path (string dir "/.git/info/grafts"))

        # Grafting the STATE.md commit itself -> incomplete-history
        (spit grafts-path (string c-open "\n"))
        (def jg1 (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "incomplete-history" (jg1 "status")) (string/format "%q" jg1))

        # Grafting a commit after STATE.md -> incomplete-history
        (spit grafts-path (string c-step " " c-open "\n"))
        (def jg2 (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "incomplete-history" (jg2 "status")) (string/format "%q" jg2))

        # Malformed info/grafts -> incomplete-history
        (spit grafts-path "not-a-valid-oid\n")
        (def jg3 (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "incomplete-history" (jg3 "status")) (string/format "%q" jg3))

        # Removing info/grafts restores normal ok outcome
        (os/rm grafts-path)
        (def jg4 (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (jg4 "status")) (string/format "%q" jg4))
        (check (= 1 (jg4 "total")))

        # Unrelated graft on another branch does not make complete HEAD history appear incomplete
        (git-in dir "checkout" "-q" "-b" "other-branch" c-open)
        (spit (string dir "/unrelated.txt") "u\n")
        (git-in dir "add" "unrelated.txt")
        (git-in dir "commit" "-q" "-m" "unrelated branch commit")
        (def c-unrel (git-out dir "rev-parse" "HEAD"))
        (git-in dir "checkout" "-q" "-")
        (spit grafts-path (string c-unrel "\n"))
        (def jg-unrel (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "ok" (jg-unrel "status")) (string/format "%q" jg-unrel))
        (check (= 1 (jg-unrel "total")))
        (os/rm grafts-path)

        # 7. Malformed and unreadable shallow metadata (via .git/shallow or GIT_SHALLOW_FILE)
        # yield advisory incomplete-history (exit 0), never a hard git failure.
        (def bad-sh (string dir "/bad-shallow"))
        (spit bad-sh "not-an-oid\n")
        (def sh-opts {:env (merge (table/clone (os/environ)) {"GIT_SHALLOW_FILE" bad-sh})})
        (def jsh-env (json/decode ((ok (run-with sh-opts dir "log" u "--since-state" "--json")) :stdout)))
        (check (= "incomplete-history" (jsh-env "status")) (string/format "%q" jsh-env))
        (check (string/find "malformed" (jsh-env "reason")) (string/format "%q" jsh-env))

        (def dot-shallow (string dir "/.git/shallow"))
        (spit dot-shallow "garbage-shallow\n")
        (defer (protect (os/rm dot-shallow))
          (def jsh-dot (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
          (check (= "incomplete-history" (jsh-dot "status")) (string/format "%q" jsh-dot))
          (os/chmod dot-shallow 8r000)
          (defer (protect (os/chmod dot-shallow 8r644))
            (def jsh-unr (json/decode ((ok (run dir "log" u "--since-state" "--json")) :stdout)))
            (check (= "incomplete-history" (jsh-unr "status")) (string/format "%q" jsh-unr))))))))

# Skill documentation links & references checks (runs in both the canonical checkout and vendored copies)

(def skill-dir
  (let [norm (string/replace-all "\\" "/" cli)
        scripts-dir (string/slice norm 0 (last (string/find-all "/" norm)))]
    (string/slice scripts-dir 0 (last (string/find-all "/" scripts-dir)))))

(defn- strip-front-matter-md [md]
  (def text (string/replace-all "\r" "" md))
  (if-let [m (peg/match ~(* "---\n" (thru "\n---\n") (position)) text)]
    (string/slice text (m 0))
    text))

(defn- extract-md-links [md]
  (def html (md4c/to-html (strip-front-matter-md md) {:github true}))
  (def dom (lexbor/parse html))
  (seq [el :in (lexbor/select dom "a[href], img[src]")
        :let [dest (or (lexbor/attr el "href") (lexbor/attr el "src"))]
        :when dest]
    (string/trim dest)))

(defn- heading-slugs [md]
  (def html (md4c/to-html (strip-front-matter-md md) {:github true}))
  (def dom (lexbor/parse html))
  (def slugs @{})
  (def seen @{})
  (each el (lexbor/select dom "h1, h2, h3, h4, h5, h6")
    (def raw (string/ascii-lower (lexbor/text el)))
    (def base (->> raw
                   (peg/replace-all ~(if-not (+ (range "az" "09") (set " -_") (range "\x80\xFF")) 1) "")
                   (string/replace-all " " "-")))
    (def n (get seen base 0))
    (put seen base (+ n 1))
    (put slugs (if (= n 0) base (string base "-" n)) true))
  slugs)

(defn- uri-scheme? [raw]
  # Require at least two scheme characters before ':' so Windows drive paths (e.g. C:/foo) are not skipped.
  (truthy? (peg/match ~(* (range "az" "AZ") (some (+ (range "az" "AZ") (range "09") (set "+.-"))) ":") raw)))

(defn- norm-rel-under [base-dir raw]
  (cond
    (or (string/find "\\" raw) (string/find "%5c" (string/ascii-lower raw))) [false "contains backslash"]
    (or (string/has-prefix? "/" raw) (peg/match ~(* (range "az" "AZ") ":") raw)) [false "absolute path"]
    (let [joined (if (empty? base-dir) raw (string base-dir "/" raw))
          out @[]]
      (var escaped false)
      (each part (string/split "/" joined)
        (case part
          "" nil
          "." nil
          ".." (if (empty? out) (set escaped true) (array/pop out))
          (array/push out part)))
      (if escaped [false "escapes skill directory"] [true (string/join out "/")]))))

(defn- regular-under? [root rel]
  (def parts (string/split "/" rel))
  (var cur root)
  (var ok true)
  (var why nil)
  (for i 0 (length parts)
    (set cur (string cur "/" (parts i)))
    (def mode (os/lstat cur :mode))
    (def want (if (= i (- (length parts) 1)) :file :directory))
    (unless (= mode want)
      (set ok false)
      (set why (cond
                 (nil? mode) "does not exist"
                 (= mode :link) "is a symlink"
                 (string "expected " want ", got " mode)))
      (break)))
  [ok why])

(defn- check-skill-links [root]
  (def errs @[])
  (def skill-md-path (string root "/SKILL.md"))
  (unless (= :file (os/lstat skill-md-path :mode))
    (array/push errs "SKILL.md missing or not a regular file")
    (break errs))
  (def skill-md (string/replace-all "\r" "" (slurp skill-md-path)))
  (def dp-lines (or (peg/match ~(any (+ (* "DP=\"chirp " (<- (to "\""))) 1)) skill-md) @[]))
  (if (not= 1 (length dp-lines))
    (array/push errs (string "SKILL.md: want 1 DP=\"chirp ...\" line, found " (length dp-lines)))
    (let [rel (first dp-lines)]
      (cond
        (or (string/has-prefix? "/" rel) (string/has-prefix? "." rel) (string/has-prefix? "$" rel)
            (peg/match ~(* (range "az" "AZ") ":") rel)
            (string/find "\\" rel)
            (has-value? (string/split "/" rel) ".."))
        (array/push errs (string "SKILL.md: DP path is not clean relative: " rel))
        (let [[nok resolved] (norm-rel-under "" rel)]
          (if (not nok)
            (array/push errs (string "SKILL.md: DP path " rel " " resolved))
            (let [[rok why] (regular-under? root resolved)]
              (unless rok (array/push errs (string "SKILL.md: DP target " rel " " why)))))))))

  (def refs-dir (string root "/references"))
  (def ref-files @[])
  (if (not= :directory (os/lstat refs-dir :mode))
    (array/push errs "references/ missing or not a real directory")
    (do
      (each name (sorted (os/dir refs-dir))
        (def rel (string "references/" name))
        (def mode (os/lstat (string refs-dir "/" name) :mode))
        (cond
          (not= mode :file) (array/push errs (string rel ": not a regular file (mode " mode ")"))
          (not (string/has-suffix? ".md" name)) (array/push errs (string rel ": unexpected non-.md file"))
          (array/push ref-files rel)))
      (when (empty? ref-files)
        (array/push errs "references/: contains no .md files"))))

  (def docs @{"SKILL.md" skill-md})
  (each rel ref-files
    (def [ok body] (protect (slurp (string root "/" rel))))
    (if ok
      (do
        (def clean (string/replace-all "\r" "" (string body)))
        (put docs rel clean)
        (def non-empty (filter |(not (empty? (string/trim $))) (string/split "\n" clean)))
        (def head (string/join (slice non-empty 0 (min 5 (length non-empty))) "\n"))
        (unless (string/find "When to read:" head)
          (array/push errs (string rel ": missing 'When to read:' opening line"))))
      (array/push errs (string rel ": unreadable"))))

  (def linked-refs @{})
  (each rel-file (sorted (keys docs))
    (def body (docs rel-file))
    (def slash (last (string/find-all "/" rel-file)))
    (def base-dir (if slash (string/slice rel-file 0 slash) ""))
    (each raw (extract-md-links body)
      (unless (uri-scheme? raw)
        (def hash-i (string/find "#" raw))
        (def path-part (if hash-i (string/slice raw 0 hash-i) raw))
        (def frag (when hash-i (string/slice raw (+ hash-i 1))))
        (if (empty? path-part)
          (when (and frag (not (empty? frag)))
            (unless ((heading-slugs body) frag)
              (array/push errs (string rel-file ": broken anchor #" frag))))
          (let [[ok resolved] (norm-rel-under base-dir path-part)]
            (if (not ok)
              (array/push errs (string rel-file ": link " raw " " resolved))
              (let [[rok why] (regular-under? root resolved)]
                (if (not rok)
                  (array/push errs (string rel-file ": broken link " raw " -> " resolved " (" why ")"))
                  (do
                    (when (and (= rel-file "SKILL.md") (string/has-prefix? "references/" resolved))
                      (put linked-refs resolved true))
                    (def [sok target-body] (protect (slurp (string root "/" resolved))))
                    (if (not sok)
                      (array/push errs (string rel-file ": unreadable link target " resolved))
                      (when (and frag (not (empty? frag)))
                        (unless ((heading-slugs (string target-body)) frag)
                          (array/push errs (string rel-file ": broken fragment " raw " in " resolved))))))))))))))

  (each rel ref-files
    (unless (linked-refs rel)
      (array/push errs (string rel ": orphan reference file not linked from SKILL.md"))))
  errs)

(test "skill markdown links and references resolve cleanly and broken links fail"
  (fn []
    # 1. Real skill directory (works in both the canonical checkout and vendored copies)
    (def real-errs (check-skill-links skill-dir))
    (check (empty? real-errs) (string "skill link errors:\n" (string/join real-errs "\n")))

    # 2. Negative tests in an isolated copy of the skill
    (def box (tmp-dir))
    (defer (sh/rm box)
      (defn make-copy [name]
        (def d (string box "/" name))
        (sh/create-dirs (string d "/references"))
        (sh/create-dirs (string d "/scripts"))
        (spit (string d "/scripts/dev-proc.janet") "# stub\n")
        (spit (string d "/SKILL.md")
              (string "# dev-proc\n\n`DP=\"chirp scripts/dev-proc.janet\"`\n\n"
                      "Read [a](references/a.md).\n"))
        (spit (string d "/references/a.md")
              "# A\n\n**When to read:** always.\n\nBack to [SKILL](../SKILL.md).\n")
        d)

      # Baseline copy passes
      (def clean (make-copy "clean"))
      (check (empty? (check-skill-links clean)) (string/format "%q" (check-skill-links clean)))

      # Broken link in SKILL.md fails
      (def bad-skill (make-copy "bad-skill"))
      (spit (string bad-skill "/SKILL.md")
            (string (slurp (string bad-skill "/SKILL.md")) "\nSee [missing](references/nope.md).\n"))
      (def e1 (check-skill-links bad-skill))
      (check (some |(and (string/find "SKILL.md" $) (string/find "references/nope.md" $)) e1)
             (string/format "%q" e1))

      # Broken relative link inside a reference file fails (e.g. wrong references/ prefix)
      (def bad-ref (make-copy "bad-ref"))
      (spit (string bad-ref "/references/a.md")
            (string (slurp (string bad-ref "/references/a.md")) "\nSee [self](references/a.md).\n"))
      (def e2 (check-skill-links bad-ref))
      (check (some |(and (string/find "references/a.md" $) (string/find "does not exist" $)) e2)
             (string/format "%q" e2))

      # Reference-style link, nested image in link, multiline destination, and link after unmatched '['
      (def md-edges (make-copy "md-edges"))
      (spit (string md-edges "/SKILL.md")
            (string (slurp (string md-edges "/SKILL.md"))
                    "\n[r][missing-ref]\n\n[missing-ref]: references/ref-missing.md\n\n"
                    "[![img](references/missing.png)](references/a.md)\n\n"
                    "[multi](\nreferences/multi-missing.md)\n\n"
                    "[unmatched then [broken](references/after-unmatched.md)\n"))
      (def em (check-skill-links md-edges))
      (each needle ["ref-missing.md" "missing.png" "multi-missing.md" "after-unmatched.md"]
        (check (some |(string/find needle $) em) (string "missed " needle " in " (string/format "%q" em))))

      # Link escaping skill directory fails
      (def esc (make-copy "esc"))
      (spit (string esc "/SKILL.md")
            (string (slurp (string esc "/SKILL.md")) "\nSee [out](../outside.md).\n"))
      (def e3 (check-skill-links esc))
      (check (some |(string/find "escapes skill directory" $) e3) (string/format "%q" e3))

      # Windows drive path and backslash path fail rather than being skipped as URI schemes
      (def win-paths (make-copy "win-paths"))
      (spit (string win-paths "/SKILL.md")
            (string (slurp (string win-paths "/SKILL.md"))
                    "\n[drive](C:/missing.md) and [bs](references\\a.md).\n"))
      (def ew (check-skill-links win-paths))
      (check (some |(and (string/find "C:/missing.md" $) (string/find "absolute path" $)) ew)
             (string/format "%q" ew))
      (check (some |(and (string/find "references" $) (string/find "backslash" $)) ew)
             (string/format "%q" ew))

      # DP paths with internal '..', Windows drive prefix, or backslashes fail
      (each [tag dp-path] [["dp-dotdot" "scripts/../scripts/dev-proc.janet"]
                           ["dp-drive" "C:/scripts/dev-proc.janet"]
                           ["dp-bs" "scripts\\dev-proc.janet"]]
        (def bad-dp (make-copy tag))
        (spit (string bad-dp "/SKILL.md")
              (string "# dev-proc\n\n`DP=\"chirp " dp-path "\"`\n\nRead [a](references/a.md).\n"))
        (def ed (check-skill-links bad-dp))
        (check (some |(string/find "not clean relative" $) ed)
               (string tag ": " (string/format "%q" ed))))

      # Orphan reference file not linked from SKILL.md fails
      (def orphan (make-copy "orphan"))
      (spit (string orphan "/references/extra.md") "# Extra\n\n**When to read:** extra.\n")
      (def e4 (check-skill-links orphan))
      (check (some |(and (string/find "references/extra.md" $) (string/find "orphan" $)) e4)
             (string/format "%q" e4))

      # Broken fragment fails
      (def bad-frag (make-copy "bad-frag"))
      (spit (string bad-frag "/SKILL.md")
            (string (slurp (string bad-frag "/SKILL.md")) "\nSee [a](references/a.md#no-such-heading).\n"))
      (def e5 (check-skill-links bad-frag))
      (check (some |(string/find "broken fragment" $) e5) (string/format "%q" e5))

      # Symlinked reference inside skill directory fails (on POSIX)
      (unless (index-of (os/which) [:windows :mingw])
        (def sym (make-copy "sym"))
        (spit (string box "/outside.md") "# Out\n\n**When to read:** never.\n")
        (os/symlink (string box "/outside.md") (string sym "/references/link.md"))
        (spit (string sym "/SKILL.md")
              (string (slurp (string sym "/SKILL.md")) "\nSee [link](references/link.md).\n"))
        (def e6 (check-skill-links sym))
        (check (some |(string/find "references/link.md" $) e6) (string/format "%q" e6))))))

# Run tests concurrently with a bounded worker pool: each test isolates its own temp directory and
# spawns children with :cd rather than mutating the process working directory.
(def WORKERS 8)
(var next-test 0)
(var ran 0)
(def done (ev/chan))
(def nworkers (min WORKERS (length tests)))
(for _ 0 nworkers
  (ev/go (fn []
           (while (< next-test (length tests))
             (def [name thunk] (tests next-test))
             (++ next-test)
             (def r (protect (thunk)))
             (++ ran)
             (unless (r 0)
               (++ failures)
               (eprint "FAIL " name ": " (string (r 1)))))
           (ev/give done true))))
(for _ 0 nworkers (ev/take done))
(assert (= ran (length tests)) (string "ran " ran " of " (length tests) " tests"))

(when (> failures 0)
  (eprint failures " test(s) failed")
  (os/exit 1))
(print "dev-proc: all tests passed")
