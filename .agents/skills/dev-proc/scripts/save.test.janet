#!/usr/bin/env chirp
# Run: chirp save.test.janet   (exits non-zero on failure)
# What dev-proc commits by itself in a root the person named that is a git repo of its own, or that its
# repo offers with a committed save = true, and what it never does.
(import spork/json)
(import spork/sh)

(def cli
  (let [file (dyn :current-file)
        abs (if (string/has-prefix? "/" file) file (string (os/cwd) "/" file))]
    (string (string/slice abs 0 (last (string/find-all "/" abs))) "/dev-proc.janet")))

(var failures 0)

(defn test [name thunk]
  (def r (protect (thunk)))
  (unless (r 0)
    (++ failures)
    (eprint "FAIL " name ": " (string (r 1)))))

(defn check [ok &opt msg] (unless ok (error (or msg "assertion failed"))))

(defn has [text part] (check (string/find part text) (string "no " (string/format "%q" part) " in " (string/format "%q" text))))

(def DEADLINE 60)

# What the run sees of the person's machine: no global git config (the real one names a real channel
# and settings), no inherited GIT_* variables (a hook exports GIT_DIR), no dev-proc settings.
(defn env-of [&opt extra]
  (def env @{})
  (eachp [k v] (os/environ)
    (unless (or (string/has-prefix? "GIT_" k) (string/has-prefix? "DEV_PROC_" k)) (put env k v)))
  (merge env {"GIT_CONFIG_GLOBAL" "/dev/null" "GIT_CONFIG_NOSYSTEM" "1"} (or extra {})))

# Starts dev-proc in `cwd` and returns at once, so that several can run together; the directory is
# changed back before anything else can run. `prefix` is a command to run it under.
(defn spawn-in [env cwd args &opt prefix]
  (def old (os/cwd))
  (os/cd cwd)
  (defer (os/cd old)
    (os/spawn [;(or prefix []) (dyn :executable) cli ;args] :pe (merge env {:out :pipe :err :pipe}))))

(defn finish [p args]
  (def [o e] (try (ev/with-deadline DEADLINE (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
               ([_] (os/proc-kill p) (error (string "no answer within " DEADLINE "s: " (string/join args " "))))))
  {:status (os/proc-wait p) :stdout (string (or o "")) :stderr (string (or e ""))})

(defn run-in [env cwd & args] (finish (spawn-in env cwd args) args))

# Runs every job [env cwd & args] at once; the results come back in the jobs' order.
(defn run-all [jobs]
  (def procs (map |(spawn-in ($ 0) ($ 1) (slice $ 2)) jobs))
  (def results (array/new-filled (length jobs) {:status -1 :stdout "" :stderr "did not finish"}))
  (def done (ev/chan))
  (eachp [i p] procs
    (ev/go (fn [] (put results i (finish p (slice (jobs i) 2))) (ev/give done i))))
  (each _ procs (ev/take done))
  results)

(defn tmp-dir []
  (def hex (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))
  (def dir (string (or (os/getenv "TMPDIR") "/tmp") "/dev-proc-save-test-" hex))
  (os/mkdir dir)
  dir)

# Runs git; returns {:status :stdout :stderr}.
(defn git-run [env dir & args]
  (def p (os/spawn ["git" "-C" dir ;args] :pe (merge env {:out :pipe :err :pipe})))
  (def [o e] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  {:status (os/proc-wait p) :stdout (string (or o "")) :stderr (string (or e ""))})

(defn git-in [env dir & args]
  (def r (git-run env dir ;args))
  (check (= 0 (r :status)) (string "git " (string/join args " ") " failed: " (r :stdout) (r :stderr)))
  (string/trim (r :stdout)))

(defn ok [r] (check (= 0 (r :status)) (string (r :stdout) (r :stderr))) r)

# The identity is the repo's own: a surrounding hook's GIT_AUTHOR_* must not be what a save commits as.
(defn init-repo [env dir]
  (git-in env dir "init" "-q")
  (git-in env dir "config" "user.name" "Repo Owner")
  (git-in env dir "config" "user.email" "owner@example.com"))

# A person's own work dir that is a repo of its own, named with --root, run from a directory that is in
# no repo at all. `f` gets {:base :root :env}.
(defn with-saved-root [f]
  (def base (tmp-dir))
  (defer (sh/rm base)
    (def root (string base "/mine"))
    (os/mkdir root)
    (def env (env-of))
    (init-repo env root)
    (f {:base base :root root :env env})))

(defn dp [c & args] (run-in (c :env) (c :base) ;args "--root" (c :root)))

(defn git-of [c & args] (git-in (c :env) (c :root) ;args))

# The commit subjects, newest first.
(defn subjects [c] (let [r (git-run (c :env) (c :root) "log" "--format=%s")] (if (= 0 (r :status)) (string/split "\n" (string/trim (r :stdout))) @[])))

(defn born? [c] (= 0 ((git-run (c :env) (c :root) "rev-parse" "--verify" "--quiet" "HEAD") :status)))

# What git itself reads as the last paragraph's trailers of a commit.
(defn trailers [c &opt rev] (git-of c "log" "-1" "--format=%(trailers:only)" (or rev "HEAD")))

(defn status-lines [c]
  (def out ((git-run (c :env) (c :root) "status" "--porcelain" "--untracked-files=all") :stdout))
  (filter |(not= $ "") (string/split "\n" out)))

(defn clean? [c] (empty? (status-lines c)))

(defn new-unit [c name &opt type]
  (string/trim ((ok (dp c "new" (or type "task") name "--id" "--owner" "BR" "--criterion" "done" "--execute")) :stdout)))

(defn hook [c name body]
  (def path (string (c :root) "/.git/hooks/" name))
  (spit path (string "#!/bin/sh\n" body "\n"))
  (os/chmod path 8r755))

(defn rm-hook [c name] (os/rm (string (c :root) "/.git/hooks/" name)))

(defn unit-dir [c id name &opt type] (string (c :root) "/" (or type "task") "/" id "-" name))

(test "every command that changes the root commits exactly what it touched, with trailers, and never pushes"
  (fn []
    (with-saved-root
      (fn [c]
        (def remote (string (c :base) "/remote.git"))
        (git-in (c :env) (c :base) "init" "-q" "--bare" remote)
        (git-of c "remote" "add" "origin" remote)
        (check (not (born? c)) "starts with an unborn HEAD")
        (def made (ok (dp c "new" "task" "alpha" "--id" "--owner" "BR" "--criterion" "done" "--execute")))
        (def id (string/trim (made :stdout)))
        (check (= (string id "\n") (made :stdout)) "--id prints the id and nothing else")
        (check (= "" (made :stderr)) (made :stderr))
        (check (deep= @["task/alpha: new"] (subjects c)) (string/format "%q" (subjects c)))
        (check (= (string "Work: " id) (trailers c)) (trailers c))
        (check (clean? c) (string/format "%q" (status-lines c)))
        (ok (dp c "note" id "evidence" "went well"))
        (check (= "task/alpha: evidence" (first (subjects c))))
        (ok (dp c "note" id "evidence" "tests pass"))
        (ok (dp c "phase" id "finalize"))
        (check (= "task/alpha: phase finalize" (first (subjects c))))
        (check (= (string "Work: " id) (trailers c)))
        # a forced forward phase override carries (forced) in the subject and the reason in the save commit body
        (def unready (string/trim ((ok (dp c "new" "task" "forced-one" "--id")) :stdout)))
        (def missing-reason (dp c "phase" unready "execute" "--force"))
        (check (= 2 (missing-reason :status)) (string/format "%q" missing-reason))
        (def forced-exec (ok (dp c "phase" unready "execute" "--force" "--reason" "spike before criteria")))
        (check (string/find "Force reason recorded in save commit: spike before criteria" (forced-exec :stdout)) (forced-exec :stdout))
        (check (= "task/forced-one: phase execute (forced)" (first (subjects c))))
        (def full-msg (git-of c "log" "-1" "--format=%B"))
        (check (string/find "Force reason: spike before criteria" full-msg) full-msg)
        (check (= (string "Work: " unready) (trailers c)))
        (check (not (string/find "## Notes" (slurp (string (unit-dir c unready "forced-one") "/STATE.md")))))
        (ok (dp c "phase" unready "finalize" "--force" "--reason" "wrapping up spike"))
        (check (string/find "Force reason: wrapping up spike" (git-of c "log" "-1" "--format=%B")))
        (ok (dp c "close" unready))
        (def decision (string/trim ((ok (dp c "record" "decision" "A call" "--read-if" "x" "--id")) :stdout)))
        (check (= (string decision ": record") (first (subjects c))))
        (check (= "" (trailers c)) "a record belongs to no unit")
        (def backlog (string/trim ((ok (dp c "record" "backlog" "Later" "--id")) :stdout)))
        (ok (dp c "priority" backlog "3"))
        (check (= (string backlog ": priority") (first (subjects c))))
        (ok (dp c "hold" backlog "needs owner review"))
        (check (= (string backlog ": hold") (first (subjects c))))
        (check (= "" (trailers c)))
        (ok (dp c "release" backlog))
        (ok (dp c "hold" id "needs owner approval"))
        (check (= (string id " task/alpha: hold") (first (subjects c))))
        (check (= (string "Work: " id) (trailers c)))
        (ok (dp c "release" id))
        (ok (dp c "note" backlog "something"))
        (check (= (string backlog ": note") (first (subjects c))))
        (def old-dir (unit-dir c id "alpha"))
        (ok (dp c "rescope" id "--name" "beta"))
        (check (= "task/beta: rescope from task/alpha" (first (subjects c))))
        (check (not (os/stat old-dir)))
        (check (not (string/find "-alpha/" (git-of c "ls-tree" "-r" "--name-only" "HEAD"))) "the old place left the tree")
        (check (string/find "-beta/STATE.md" (git-of c "ls-tree" "-r" "--name-only" "HEAD")))
        (check (clean? c) (string/format "%q" (status-lines c)))
        (check (= "" (git-in (c :env) remote "for-each-ref")) "nothing was pushed")))))

(test "create and close with no manual commit, then dig finds the last version and the trailer"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "short-lived"))
        (ok (dp c "note" id "evidence" "the last words"))
        (ok (dp c "phase" id "finalize"))
        (def closed (ok (dp c "close" id)))
        (has (closed :stdout) "deleted")
        (check (not (os/stat (unit-dir c id "short-lived"))))
        (check (= "task/short-lived: close" (first (subjects c))))
        (check (= (string "Work: " id) (trailers c)))
        (check (clean? c) (string/format "%q" (status-lines c)))
        (def d (ok (dp c "dig" id)))
        (has (d :stdout) (string "commits with a trailer for " id))
        (has (d :stdout) "task/short-lived: close")
        (has (d :stdout) "the last words")
        (has (d :stdout) "# task/short-lived")))))

(test "a scrap commit carries the Decision: trailer"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "abandoned"))
        (def decision (string/trim ((ok (run-in (c :env) (c :base) "record" "decision" "Why" "--read-if" "x" "--id" "--root" (c :root))) :stdout)))
        (ok (dp c "phase" id "finalize"))
        (ok (dp c "close" id "--scrap" "--decision" decision))
        (check (= "task/abandoned: scrap" (first (subjects c))))
        (check (= (string "Work: " id "\nDecision: " decision) (trailers c)) (trailers c))))))

(test "close saves hand edits as the last version before it deletes, and the guard stays behind it"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "edited"))
        (ok (dp c "phase" id "finalize"))
        (def dir (unit-dir c id "edited"))
        (spit (string dir "/STATE.md") (string (slurp (string dir "/STATE.md")) "\nhand-written line\n"))
        (spit (string dir "/notes.md") "my notes\n")
        (ok (dp c "close" id))
        (check (deep= @["task/edited: close" "task/edited: last version" "task/edited: phase finalize" "task/edited: new"] (subjects c))
               (string/format "%q" (subjects c)))
        (def d (ok (dp c "dig" id)))
        (has (d :stdout) "hand-written line")
        (has (d :stdout) "my notes")))
    # What no commit can hold is still refused by the guard, with the save remedy named.
    (with-saved-root
      (fn [c]
        (spit (string (c :root) "/.gitignore") "*.tmp\n")
        (def id (new-unit c "guarded"))
        (ok (dp c "phase" id "finalize"))
        (def dir (unit-dir c id "guarded"))
        (spit (string dir "/scratch.tmp") "x\n")
        (def r (dp c "close" id))
        (check (not= 0 (r :status)))
        (has (r :stderr) "scratch.tmp (not in HEAD, ignored)")
        (has (r :stderr) "dev-proc save")
        (check (os/stat (string dir "/STATE.md")))))))

(test "new --from saves the backlog item before consuming it"
  (fn []
    (with-saved-root
      (fn [c]
        (def b (string/trim ((ok (dp c "record" "backlog" "Idea" "--id")) :stdout)))
        (def name (find |(string/has-prefix? b $) (os/dir (string (c :root) "/backlog"))))
        (def file (string (c :root) "/backlog/" name))
        (spit file (string (slurp file) "\nlate thought\n"))
        (def id (string/trim ((ok (dp c "new" "task" "from-idea" "--from" b "--id")) :stdout)))
        (check (= "task/from-idea: new" (first (subjects c))))
        (check (= (string b ": last version") (get (subjects c) 1)) (string/format "%q" (subjects c)))
        (has (git-of c "show" (string "HEAD~1:backlog/" name)) "late thought")
        (check (clean? c))
        (has ((ok (dp c "dig" b)) :stdout) "late thought")))))

(test "record --supersedes and drop save the last version too"
  (fn []
    (with-saved-root
      (fn [c]
        (def old (string/trim ((ok (dp c "record" "decision" "Old" "--read-if" "x" "--id")) :stdout)))
        (def file (string (c :root) "/decisions/" (find |(string/has-prefix? old $) (os/dir (string (c :root) "/decisions")))))
        (spit file (string (slurp file) "\nunsaved edit\n"))
        (def new-id (string/trim ((ok (dp c "record" "decision" "New" "--read-if" "x" "--supersedes" old "--id")) :stdout)))
        (check (= (string new-id ": record") (first (subjects c))))
        (check (= (string "Supersedes: " old) (trailers c)) (trailers c))
        (check (= (string old ": last version") (get (subjects c) 1)) (string/format "%q" (subjects c)))
        (has ((ok (dp c "dig" old)) :stdout) "unsaved edit")
        (def b (string/trim ((ok (dp c "record" "backlog" "Stale" "--id")) :stdout)))
        (ok (dp c "drop" b))
        (check (= (string b ": drop") (first (subjects c))))
        (check (clean? c))
        (has ((ok (dp c "dig" b)) :stdout) "# B-")))))

(test "what others staged, edited or left untracked stays exactly as it was, the index included"
  (fn []
    (with-saved-root
      (fn [c]
        (def root (c :root))
        (spit (string root "/other.txt") "v1\n")
        (spit (string root "/edited.txt") "v1\n")
        (git-of c "add" "other.txt" "edited.txt")
        (git-of c "commit" "-q" "-m" "base")
        (spit (string root "/other.txt") "v2 staged\n")
        (git-of c "add" "other.txt")
        (spit (string root "/edited.txt") "v2 unstaged\n")
        (spit (string root "/staged-new.txt") "new\n")
        (git-of c "add" "staged-new.txt")
        (spit (string root "/untracked.txt") "u\n")
        (def index-before (git-of c "diff" "--cached" "--name-status"))
        (def id (new-unit c "beside"))
        (ok (dp c "note" id "evidence" "more"))
        (check (= index-before (git-of c "diff" "--cached" "--name-status")) "the index is as it was")
        (check (= "v2 unstaged\n" (string (slurp (string root "/edited.txt")))) "the edit is on disk")
        (check (= "v2 staged" (git-of c "show" ":other.txt")) "staged content kept")
        (check (deep= (sorted [" M edited.txt" "?? untracked.txt" "A  staged-new.txt" "M  other.txt"]) (sorted (status-lines c)))
               (string/format "%q" (status-lines c)))
        (each rev ["HEAD" "HEAD~1"]
          (each f (filter |(not= $ "") (string/split "\n" (git-of c "show" "--name-only" "--format=" rev)))
            (check (string/has-prefix? "task/" f) (string rev " committed " f))))))))

(test "a held index.lock that is released meanwhile only delays the save"
  (fn []
    (with-saved-root
      (fn [c]
        (def lock (string (c :root) "/.git/index.lock"))
        (spit lock "")
        (ev/go (fn [] (ev/sleep 1) (os/rm lock)))
        (def r (ok (dp c "new" "task" "delayed" "--id" "--owner" "BR" "--criterion" "done")))
        (check (= "" (r :stderr)) (r :stderr))
        (check (deep= @["task/delayed: new"] (subjects c)))
        (check (clean? c))))))

(test "an index.lock that is never released makes a save a warning, and a deletion a refusal"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "locked"))
        (ok (dp c "phase" id "finalize"))
        (def lock (string (c :root) "/.git/index.lock"))
        (def dir (unit-dir c id "locked"))
        (spit lock "")
        (def r (dp c "note" id "evidence" "while locked"))
        (check (= 0 (r :status)) "the change was made, so the exit stays 0")
        (has (r :stderr) "not saved")
        (has (r :stderr) "dev-proc save --root")
        (has (slurp (string dir "/STATE.md")) "while locked")
        (def edited (spit (string dir "/more.md") "x\n"))
        (def closing (dp c "close" id))
        (check (not= 0 (closing :status)))
        (has (closing :stderr) "nothing was changed")
        (check (os/stat (string dir "/STATE.md")) "nothing was deleted")
        (os/rm lock)
        (def saved (ok (dp c "save")))
        (has (saved :stdout) "saved")
        (check (clean? c))
        (check (= "save" (first (subjects c))))))))

(test "a failing commit hook warns after a change, refuses before a deletion, and is not retried"
  (fn []
    (with-saved-root
      (fn [c]
        (def marker (string (c :base) "/hook-ran"))
        (hook c "pre-commit" (string "echo ran >> " marker "\necho 'hook says no' >&2\nexit 1"))
        (def started (os/clock :monotonic))
        (def r (dp c "new" "task" "unsaved" "--json" "--owner" "BR" "--criterion" "done"))
        (check (< (- (os/clock :monotonic) started) 4) "a hook failure is not a lock to wait for")
        (check (= 0 (r :status)) (r :stderr))
        (def j (json/decode (r :stdout)))
        (def id (j "id"))
        (has (r :stderr) "not saved")
        (has (r :stderr) "hook says no")
        (has (r :stderr) "dev-proc save --root")
        (check (os/stat marker) "the person's hook ran")
        (check (not (born? c)))
        # nothing was ever committed, so the old path is untracked and gone when the unit moves
        (rm-hook c "pre-commit")
        (def moved (ok (dp c "rescope" id "--name" "renamed")))
        (check (= "" (moved :stderr)) (moved :stderr))
        (check (deep= @["task/renamed: rescope from task/unsaved"] (subjects c)) (string/format "%q" (subjects c)))
        (check (clean? c))
        # a deletion is refused while its last version cannot be saved
        (ok (dp c "phase" id "finalize"))
        (def dir (unit-dir c id "renamed"))
        (spit (string dir "/more.md") "x\n")
        (hook c "pre-commit" "echo 'hook says no' >&2\nexit 1")
        (def closing (dp c "close" id))
        (check (not= 0 (closing :status)))
        (has (closing :stderr) "hook says no")
        (has (closing :stderr) "nothing was changed")
        (check (os/stat (string dir "/more.md")))
        # so is a record that supersedes, and the new record is not written
        (rm-hook c "pre-commit")
        (def old (string/trim ((ok (dp c "record" "decision" "Old" "--read-if" "x" "--id")) :stdout)))
        (def file (string (c :root) "/decisions/" (find |(string/has-prefix? old $) (os/dir (string (c :root) "/decisions")))))
        (spit file (string (slurp file) "\nedit\n"))
        (hook c "pre-commit" "exit 1")
        (def before (os/dir (string (c :root) "/decisions")))
        (def superseding (dp c "record" "decision" "New" "--read-if" "x" "--supersedes" old))
        (check (not= 0 (superseding :status)))
        (check (deep= before (os/dir (string (c :root) "/decisions"))) "no record was written or removed")))))

(test "a hook's git environment does not send the save to the repo being committed"
  (fn []
    (with-saved-root
      (fn [c]
        (def other (string (c :base) "/other"))
        (os/mkdir other)
        (init-repo (c :env) other)
        (spit (string other "/file.txt") "x\n")
        (git-in (c :env) other "add" "file.txt")
        (git-in (c :env) other "commit" "-q" "-m" "theirs")
        (spit (string other "/staged.txt") "y\n")
        (git-in (c :env) other "add" "staged.txt")
        (def id (new-unit c "inside-hook"))
        (def in-hook (env-of {"GIT_DIR" (string other "/.git") "GIT_INDEX_FILE" (string other "/.git/index")
                              "GIT_AUTHOR_NAME" "Hook Author" "GIT_AUTHOR_EMAIL" "hook@example.com"
                              "GIT_COMMITTER_NAME" "Hook Author" "GIT_COMMITTER_EMAIL" "hook@example.com"
                              "GIT_AUTHOR_DATE" "2001-02-03T04:05:06" "GIT_COMMITTER_DATE" "2001-02-03T04:05:06"}))
        (def r (ok (run-in in-hook other "note" id "evidence" "from a hook" "--root" (c :root))))
        (check (= "Repo Owner owner@example.com" (git-of c "log" "-1" "--format=%an %ae")) "the commit is the repo's own identity")
        (check (not (string/find "2001" (git-of c "log" "-1" "--format=%ad"))) "and its own time")
        (check (= "" (r :stderr)) (r :stderr))
        (check (= "task/inside-hook: evidence" (first (subjects c))))
        (check (deep= @["theirs"] (string/split "\n" (git-in (c :env) other "log" "--format=%s"))) "the other repo got no commit")
        (check (= "A  staged.txt" (git-in (c :env) other "status" "--porcelain")) "and kept its index")))))

(test "a root that is a symlink is saved in the repo it really is"
  (fn []
    (with-saved-root
      (fn [c]
        (def link (string (c :base) "/link"))
        (check (= 0 (os/proc-wait (os/spawn ["ln" "-s" (c :root) link] :p))))
        (def made (ok (run-in (c :env) (c :base) "new" "task" "linked" "--id" "--owner" "BR" "--criterion" "done" "--root" link)))
        (check (= "" (made :stderr)) (made :stderr))
        (check (deep= @["task/linked: new"] (subjects c)))
        (check (clean? c))))))

(test "the root is named by --root, DEV_PROC_ROOT or dev-proc.root, in or out of a repo"
  (fn []
    (with-saved-root
      (fn [c]
        (def env-named (env-of {"DEV_PROC_ROOT" (c :root)}))
        (ok (run-in env-named (c :base) "new" "task" "by-env" "--id"))
        (check (deep= @["task/by-env: new"] (subjects c)) (string/format "%q" (subjects c)))
        (def project (string (c :base) "/project"))
        (os/mkdir project)
        (git-in (c :env) project "init" "-q")
        (git-in (c :env) project "config" "dev-proc.root" (c :root))
        (ok (run-in (c :env) project "new" "task" "by-config" "--id"))
        (check (= "task/by-config: new" (first (subjects c))))
        (check (empty? (status-lines {:env (c :env) :root project})) "the project repo saw nothing")))))

(test "a root found by searching, or inside a larger repo, is never committed by dev-proc"
  (fn []
    (def base (tmp-dir))
    (defer (sh/rm base)
      (def env (env-of))
      (def team (string base "/team"))
      (os/mkdir team)
      (git-in env team "init" "-q")
      (ok (run-in env team "init"))
      (def made (ok (run-in env team "new" "task" "plain" "--id")))
      (check (= "" (made :stderr)))
      (check (not= 0 ((git-run env team "rev-parse" "--verify" "--quiet" "HEAD") :status)) "the team repo has no commit")
      (def refused (run-in env team "save"))
      (check (not= 0 (refused :status)))
      (has (refused :stderr) "found by searching")
      (def status (ok (run-in env team "status")))
      (check (not (string/find "unsaved" (status :stdout))) (status :stdout))
      (def json-status (json/decode ((ok (run-in env team "status" "--json")) :stdout)))
      (check (nil? (json-status "unsaved")) "a team root's JSON is as it was")
      # named, but inside a larger repo
      (os/mkdir (string team "/.mine"))
      (ok (run-in env team "new" "task" "mine" "--id" "--root" (string team "/.mine")))
      (def larger (run-in env team "save" "--root" (string team "/.mine")))
      (check (not= 0 (larger :status)))
      (has (larger :stderr) "larger repo")
      (check (not= 0 ((git-run env team "rev-parse" "--verify" "--quiet" "HEAD") :status)))
      # a nested repo found by searching, as a checkout could plant one
      (def nested (string base "/outer"))
      (os/mkdir nested)
      (git-in env nested "init" "-q")
      (os/mkdir (string nested "/.work"))
      (git-in env (string nested "/.work") "init" "-q")
      (ok (run-in env nested "new" "task" "planted" "--id"))
      (check (not= 0 ((git-run env (string nested "/.work") "rev-parse" "--verify" "--quiet" "HEAD") :status)) "nothing was committed in it")
      (check (not= 0 ((run-in env nested "save") :status))))))

# A repo with a work dir inside it (not at its top), named from a directory that is in no repo. `marker`
# is the text of the .dev-proc.toml beside the work dir (nil: none) and `committed?` whether HEAD holds
# it. `f` gets {:base :root :shelf :env}.
(defn with-shelf [marker committed? f]
  (def base (tmp-dir))
  (defer (sh/rm base)
    (def shelf (string base "/shelf"))
    (os/mkdir shelf)
    (def env (env-of))
    (init-repo env shelf)
    (os/mkdir (string shelf "/.work"))
    (spit (string shelf "/README.md") "a shelf\n")
    (git-in env shelf "add" "README.md")
    (when marker
      (spit (string shelf "/.dev-proc.toml") marker)
      (when committed? (git-in env shelf "add" ".dev-proc.toml")))
    (git-in env shelf "commit" "-q" "-m" "shelf")
    (f {:base base :shelf shelf :root (string shelf "/.work") :env env})))

(defn commit-count [c] (scan-number (git-in (c :env) (c :shelf) "rev-list" "--count" "HEAD")))

(def OFFER "save = true\n")

(test "a named root in another repo that commits save = true is saved, as its own paths only"
  (fn []
    (with-shelf OFFER true
      (fn [c]
        (spit (string (c :shelf) "/other.txt") "someone else's\n")
        (git-in (c :env) (c :shelf) "add" "other.txt")
        (def id (new-unit c "offered"))
        (check (= "task/offered: new" (git-in (c :env) (c :shelf) "log" "-1" "--format=%s")))
        (check (= (string "Work: " id) (git-in (c :env) (c :shelf) "log" "-1" "--format=%(trailers:only)")))
        (def changed (string/split "\n" (git-in (c :env) (c :shelf) "diff-tree" "--no-commit-id" "--name-only" "-r" "HEAD")))
        (check (and (not (empty? changed)) (all |(string/has-prefix? ".work/" $) changed)) (string/format "%q" changed))
        (check (= "A  other.txt" (git-in (c :env) (c :shelf) "status" "--porcelain")) "the staged file is still staged only")))))

(test "a root in another repo is not saved without a committed save = true for this very work dir, and the reason says which"
  (fn []
    (each [marker committed? want unwanted]
          [[nil false "committed .dev-proc.toml beside it that sets save = true" "not committed"]
           [OFFER false "not committed there as a regular file" "does not set"]
           ["save = false\n" true "does not set save = true" "not committed"]
           ["save = true\nwork_dir = \".tasks\"\n" true "names .tasks as the work dir" "not committed"]]
      (with-shelf marker committed?
        (fn [c]
          (def before (commit-count c))
          (ok (dp c "new" "task" "plain" "--id"))
          (def refused (dp c "save"))
          (check (not= 0 (refused :status)))
          (has (refused :stderr) "larger repo")
          (has (refused :stderr) want)
          (check (not (string/find unwanted (refused :stderr))) (refused :stderr))
          (check (= before (commit-count c)) "nothing was committed"))))))

(test "the repo a command runs in never offers its own root for saves"
  (fn []
    (with-shelf OFFER true
      (fn [c]
        (def before (commit-count c))
        (ok (run-in (c :env) (c :shelf) "new" "task" "mine" "--id" "--root" (c :root)))
        (def refused (run-in (c :env) (c :shelf) "save" "--root" (c :root)))
        (check (not= 0 (refused :status)))
        (has (refused :stderr) "the one you run in")
        (check (= before (commit-count c)) "nothing was committed")))))

(test "a linked worktree of the repo that holds the root is the repo you run in"
  (fn []
    (with-shelf OFFER true
      (fn [c]
        (def worktree (string (c :base) "/linked"))
        (git-in (c :env) (c :shelf) "worktree" "add" "-q" "-b" "side" worktree)
        (def before (commit-count c))
        (ok (run-in (c :env) worktree "new" "task" "probe" "--id" "--root" (c :root)))
        (def refused (run-in (c :env) worktree "save" "--root" (c :root)))
        (check (not= 0 (refused :status)))
        (has (refused :stderr) "the one you run in")
        (check (= before (commit-count c)) "nothing was committed")))))

(test "the offer is what HEAD holds: a working copy edited to save = true offers nothing"
  (fn []
    (with-shelf "save = false\n" true
      (fn [c]
        (spit (string (c :shelf) "/.dev-proc.toml") OFFER)
        (def before (commit-count c))
        (ok (dp c "new" "task" "edited" "--id"))
        (def refused (dp c "save"))
        (check (not= 0 (refused :status)))
        (has (refused :stderr) "does not set save = true")
        (check (= before (commit-count c)) "nothing was committed")))))

(test "close in an opted-in root saves the last version and the deletion"
  (fn []
    (with-shelf OFFER true
      (fn [c]
        (def id (new-unit c "short"))
        (ok (dp c "note" id "evidence" "the last words"))
        (ok (dp c "phase" id "finalize"))
        (ok (dp c "close" id))
        (check (= "task/short: close" (git-in (c :env) (c :shelf) "log" "-1" "--format=%s")))
        (check (empty? (git-in (c :env) (c :shelf) "status" "--porcelain")))
        (check (string/find "the last words" (git-in (c :env) (c :shelf) "log" "-p" "--all" "--format=")) "the last version is in history")))))

(test "a save that is not a boolean stops the command like a bad work_dir"
  (fn []
    (with-shelf "save = \"yes\"\n" true
      (fn [c]
        (def r (dp c "status"))
        (check (not= 0 (r :status)))
        (has (r :stderr) "save must be true or false")))))

(test "save commits hand edits: named units and records, or everything including closed/"
  (fn []
    (with-saved-root
      (fn [c]
        (def a (new-unit c "first"))
        (def b (new-unit c "second"))
        (spit (string (unit-dir c a "first") "/extra.md") "a\n")
        (spit (string (unit-dir c b "second") "/extra.md") "b\n")
        (def one (ok (dp c "save" "task/first")))
        (has (one :stdout) "saved 1 file")
        (check (= "save task/first" (first (subjects c))))
        (check (= (string "Work: " a) (trailers c)))
        (check (deep= @["?? task/" ] (map |(string (string/slice $ 0 3) (first (string/split "/" (string/slice $ 3)))  "/") (status-lines c))))
        (os/mkdir (string (c :root) "/closed"))
        (spit (string (c :root) "/closed/old.md") "kept\n")
        (ok (dp c "save"))
        (check (= "save" (first (subjects c))))
        (check (= (string "Work: " b) (trailers c)))
        (check (clean? c))
        (check (string/find "closed/old.md" (git-of c "ls-tree" "-r" "--name-only" "HEAD")))
        (def nothing (ok (dp c "save")))
        (has (nothing :stdout) "nothing to save")
        (def before (length (subjects c)))
        (ok (dp c "save"))
        (check (= before (length (subjects c))) "a save with nothing to save makes no commit")))))

(test "save --message keeps a person's words out of the trailer block"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "worded"))
        (spit (string (unit-dir c id "worded") "/extra.md") "x\n")
        (ok (dp c "save" "--message" "my subject\n\nSome prose, and a Work: mention mid-line."))
        (check (= "my subject" (first (subjects c))))
        (check (= (string "Work: " id) (trailers c)) "git reads only dev-proc's block as the trailers")
        (has (git-of c "log" "-1" "--format=%B") "Some prose")
        (each line ["Work: U-FAKEFAKEFAKEFAKE" "supersedes: D-X" "Decision: D-X" "Directive: O-X" "---" "--- cut"]
          (def r (dp c "save" "--message" (string "words\n" line)))
          (check (= 2 (r :status)) (string "a line reading " line " is a usage error")))
        (check (= 2 ((dp c "save" "--message" "") :status)) "an empty message is a usage error")))))

(test "save refuses where dev-proc does not save, and its failures are nonzero"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "failing"))
        (spit (string (unit-dir c id "failing") "/extra.md") "x\n")
        (hook c "pre-commit" "echo 'no commits today' >&2\nexit 1")
        (def r (dp c "save"))
        (check (not= 0 (r :status)))
        (has (r :stderr) "no commits today")
        (check (not (clean? c)))))
    (def base (tmp-dir))
    (defer (sh/rm base)
      (def plain (string base "/plain"))
      (os/mkdir plain)
      (def r (run-in (env-of) base "save" "--root" plain))
      (check (not= 0 (r :status)))
      (has (r :stderr) "no git repo"))))

(test "a title or name in the subject stays one line"
  (fn []
    (with-saved-root
      (fn [c]
        (def odd (string (c :root) "/task/U-AAAAAAAAAAAAAAAA-x\nWork: U-BBBBBBBBBBBBBBBB"))
        (os/mkdir (string (c :root) "/task"))
        (os/mkdir odd)
        (spit (string odd "/STATE.md") "---\nphase: execute\n---\n")
        (ok (dp c "save" (string "task/U-AAAAAAAAAAAAAAAA-x\nWork: U-BBBBBBBBBBBBBBBB")))
        (check (deep= @["save task/U-AAAAAAAAAAAAAAAA-x Work: U-BBBBBBBBBBBBBBBB"] (subjects c)) (string/format "%q" (subjects c)))
        (check (= "" (trailers c)) (trailers c))))))

(test "status counts unsaved files one by one, takes no lock and runs no fsmonitor hook; a failed count is a root problem"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "counted"))
        (def dir (unit-dir c id "counted"))
        (os/mkdir (string dir "/more"))
        (spit (string dir "/more/a.md") "a\n")
        (spit (string dir "/more/b.md") "b\n")
        (spit (string dir "/STATE.md") (string (slurp (string dir "/STATE.md")) "\nedit\n"))
        (def marker (string (c :base) "/fsmonitor-ran"))
        (def script (string (c :base) "/fsmonitor.sh"))
        (spit script (string "#!/bin/sh\necho ran >> " marker "\n"))
        (os/chmod script 8r755)
        (git-of c "config" "core.fsmonitor" script)
        (def lock (string (c :root) "/.git/index.lock"))
        (spit lock "")
        (def text (ok (dp c "status")))
        (has (text :stdout) "3 unsaved")
        (check (= 3 ((json/decode ((ok (dp c "status" "--json")) :stdout)) "unsaved")))
        (check (not (os/stat marker)) "the fsmonitor hook did not run")
        (check (os/stat lock) "the lock is another git's, and status left it")
        (os/rm lock)
        (git-of c "config" "--unset" "core.fsmonitor")
        (ok (dp c "save"))
        (has ((ok (dp c "status")) :stdout) "0 unsaved")
        (check (= 0 ((json/decode ((ok (dp c "status" "--json")) :stdout)) "unsaved")))
        # an index git cannot read: the count is lost, status is not
        (spit (string (c :root) "/.git/index") "not an index")
        (def broken (ok (dp c "status")))
        (has (broken :stdout) "unsaved count unavailable")
        (def j (json/decode ((ok (dp c "status" "--json")) :stdout)))
        (check (nil? (j "unsaved")))
        (has (string/join (j "problems") "\n") "unsaved count unavailable")))))

# ---------- commands that run at once

(defn job [c & args] [(c :env) (c :base) ;args "--root" (c :root)])

# Every job ended 0 with nothing on stderr: no save was lost to a lock, a ref or another save.
(defn all-ok [results]
  (eachp [i r] results
    (check (and (= 0 (r :status)) (= "" (r :stderr))) (string "job " i " ended " (r :status) ": " (r :stdout) (r :stderr)))))

(defn committed-state [c id]
  (def path (find |(and (string/find id $) (string/has-suffix? "STATE.md" $)) (string/split "\n" (git-of c "ls-tree" "-r" "--name-only" "HEAD"))))
  (check path (string "no STATE.md of " id " in HEAD"))
  (git-of c "show" (string "HEAD:" path)))

(def WORDS ["alpha" "bravo" "charlie" "delta" "echo" "foxtrot" "golf" "hotel"])

(test "parallel changes to different units are all saved, none lost and nothing left staged"
  (fn []
    (with-saved-root
      (fn [c]
        (def ids (map |(new-unit c $) WORDS))
        (all-ok (run-all (seq [i :range [0 24]] (job c "note" (ids (% i 8)) "evidence" (string "mark-" i)))))
        (check (clean? c) (string/format "%q" (status-lines c)))
        (check (= "" (git-of c "diff" "--cached" "--name-only")) "nothing is left staged")
        (each i (range 24) (has (committed-state c (ids (% i 8))) (string "mark-" i)))
        (check (= (+ 8 24) (length (subjects c))) (string/format "%q" (subjects c)))))))

(test "parallel notes on one unit leave a whole STATE.md that still closes"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "busy"))
        (for round 0 2
          (all-ok (run-all (seq [i :range [0 20]] (job c "note" id "evidence" (string "mark-" round "-" i))))))
        (def state (committed-state c id))
        (each round (range 2) (each i (range 20) (has state (string "mark-" round "-" i))))
        (check (clean? c))
        (ok (dp c "note" id "evidence" "done"))
        (ok (dp c "phase" id "finalize"))
        (ok (dp c "close" id))))))

(test "parallel new makes every unit and saves each"
  (fn []
    (with-saved-root
      (fn [c]
        (def results (run-all (seq [i :range [0 12]] (job c "new" "task" (string (WORDS (% i 8)) "-" i) "--id"))))
        (all-ok results)
        (check (= 12 (length (subjects c))))
        (each r results (has (git-of c "ls-tree" "-r" "--name-only" "HEAD") (string/trim (r :stdout))))
        (check (clean? c))))))

(test "a close racing a note never drops the note it acknowledged"
  (fn []
    (for round 0 4
      (with-saved-root
        (fn [c]
          (def id (new-unit c "racing"))
          (ok (dp c "note" id "evidence" "done"))
          (ok (dp c "phase" id "finalize"))
          (def [noted closed] (run-all [(job c "note" id "evidence" "late word") (job c "close" id)]))
          (check (= 0 (closed :status)) (closed :stderr))
          (when (= 0 (noted :status))
            (has ((ok (dp c "dig" id)) :stdout) "late word"))
          (check (clean? c)))))))

(test "a slow hook makes parallel saves wait for each other, not fail"
  (fn []
    (with-saved-root
      (fn [c]
        (def ids (map |(new-unit c $) (slice WORDS 0 4)))
        (hook c "pre-commit" "sleep 1")
        (all-ok (run-all (seq [i :range [0 8]] (job c "note" (ids (% i 4)) "evidence" (string "slow-" i)))))
        (check (clean? c))))))

(defn host-name [] (string/trim (slurp "/proc/sys/kernel/hostname")))

# What a lock says of its maker: host, pid namespace, user and pid; `override` changes one of them.
(defn lock-text [pid &opt override]
  (def parts @{:host (host-name) :namespace (os/readlink "/proc/self/ns/pid") :user (string (os/stat "/proc/self" :uid)) :pid (string pid)})
  (merge-into parts (or override {}))
  (string (parts :host) " " (parts :namespace) " " (parts :user) " " (parts :pid) "\n"))

(defn gone-pid [] (let [p (os/spawn ["true"] :p)] (os/proc-wait p) (p :pid)))

(test "a lock left by a dead dev-proc is taken over, and a live one is waited for"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "ghost"))
        (def lock (string (c :root) "/.git/dev-proc.lock"))
        (spit lock (lock-text (gone-pid)))
        (def started (os/clock :monotonic))
        (def r (ok (dp c "note" id "evidence" "after the ghost")))
        (check (= "" (r :stderr)) (r :stderr))
        (check (not (os/stat lock)) "the lock is let go")
        (spit lock (lock-text (os/getpid)))
        (ev/go (fn [] (ev/sleep 1.5) (os/rm lock)))
        (def waited (os/clock :monotonic))
        (ok (dp c "note" id "evidence" "after the live one"))
        (check (>= (- (os/clock :monotonic) waited) 1) "it waited for the holder")
        (check (clean? c))))))

(test "a lock of another pid namespace or user is not judged by its pid: it is waited for, then taken over when old"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "foreign"))
        (def lock (string (c :root) "/.git/dev-proc.lock"))
        (each other [{:namespace "pid:[1]"} {:host "elsewhere"}]
          # Its pid is dead here, but here is not where it lives.
          (spit lock (lock-text (gone-pid) other))
          (def p (spawn-in (c :env) (c :base) ["note" id "evidence" "foreign" "--root" (c :root)]))
          (ev/sleep 1.5)
          (check (os/stat lock) (string "the lock was kept: " (string/format "%q" other)))
          (os/rm lock)
          (ok (finish p ["note"])))
        (spit lock (lock-text (gone-pid) {:namespace "pid:[1]"}))
        (check (= 0 (os/execute ["touch" "-d" "3 hours ago" lock] :p)))
        (def r (ok (dp c "note" id "evidence" "after a long age")))
        (check (= "" (r :stderr)) (r :stderr))
        (check (not (os/stat lock)))
        (check (clean? c))))))

(defn others-visible? []
  (def mine (os/stat "/proc/self" :uid))
  (truthy? (find |(and (scan-number $) (when-let [uid (os/stat (string "/proc/" $) :uid)] (not= uid mine))) (os/dir "/proc"))))

(test "another user's lock is judged by its pid where /proc shows other users' processes"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "otheruser"))
        (def lock (string (c :root) "/.git/dev-proc.lock"))
        (if (others-visible?)
          (do
            # pid 1 is alive and not ours: it is waited for
            (spit lock (lock-text 1 {:user "0"}))
            (def p (spawn-in (c :env) (c :base) ["note" id "evidence" "alive" "--root" (c :root)]))
            (ev/sleep 1.5)
            (check (os/stat lock) "a live holder of another user is waited for")
            (os/rm lock)
            (ok (finish p ["note"]))
            # a dead one is taken over at once, not after an hour
            (spit lock (lock-text (gone-pid) {:user "99999"}))
            (def r (ok (dp c "note" id "evidence" "dead")))
            (check (= "" (r :stderr)) (r :stderr))
            (check (not (os/stat lock))))
          # /proc hides them: it cannot be judged, so it is waited for
          (do
            (spit lock (lock-text (gone-pid) {:user "99999"}))
            (def p (spawn-in (c :env) (c :base) ["note" id "evidence" "hidden" "--root" (c :root)]))
            (ev/sleep 1.5)
            (check (os/stat lock))
            (os/rm lock)
            (ok (finish p ["note"]))))))))

(test "SIGTERM and SIGINT release the lock and end the process as the signal would"
  (fn []
    (each [sig status] [[:term 143] [:int 130]]
      (with-saved-root
        (fn [c]
          (def id (new-unit c "killed"))
          (def lock (string (c :root) "/.git/dev-proc.lock"))
          (def marker (string (c :base) "/in-hook"))
          # The hook is where the save waits, holding the lock.
          (hook c "pre-commit" (string "touch " marker "; exec sleep 5"))
          (def p (spawn-in (c :env) (c :base) ["note" id "evidence" "killed" "--root" (c :root)]))
          (var waited 0)
          (while (and (not (os/stat marker)) (< waited 200)) (ev/sleep 0.05) (++ waited))
          (check (os/stat lock) "the save holds the lock")
          (os/proc-kill p false sig)
          (def r (finish p ["note"]))
          (check (= status (r :status)) (string sig " ended with " (r :status)))
          (check (not (os/stat lock)) (string "the lock is let go after " sig)))))))

(test "a fresh reaping guard of somebody else is never removed by a waiter"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "otherguard"))
        (def lock (string (c :root) "/.git/dev-proc.lock"))
        (def guard (string lock ".reap"))
        (spit lock (lock-text (gone-pid)))
        (spit guard (lock-text (os/getpid)))
        (def p (spawn-in (c :env) (c :base) ["note" id "evidence" "waits" "--root" (c :root)]))
        (ev/sleep 1.5)
        (check (= (lock-text (os/getpid)) (string (slurp guard))) "the guard is as its maker left it")
        (check (os/stat lock) "and the dead lock is still there: its reaping belongs to the guard's maker")
        (os/rm guard)
        (ok (finish p ["note"]))
        (check (not (os/stat guard)))))))

(test "a reaping guard left by a dead waiter does not block"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "guarded"))
        (def lock (string (c :root) "/.git/dev-proc.lock"))
        (spit lock (lock-text (gone-pid)))
        (spit (string lock ".reap") (lock-text (gone-pid)))
        (check (= 0 (os/execute ["touch" "-d" "1 minute ago" (string lock ".reap")] :p)))
        (def r (ok (dp c "note" id "evidence" "past a stale guard")))
        (check (= "" (r :stderr)) (r :stderr))
        (check (not (os/stat (string lock ".reap"))))
        (check (clean? c))))))

# ---------- where a save would be lost

(test "nothing is saved off a branch or in a rebase or bisect, and a deletion is refused there"
  (fn []
    (def scenes
      [["a detached HEAD" (fn [c] (git-of c "checkout" "-q" "--detach")) (fn [c b] (git-of c "checkout" "-q" b))]
       ["a bisect" (fn [c] (spit (string (c :root) "/.git/BISECT_LOG") "")) (fn [c b] (os/rm (string (c :root) "/.git/BISECT_LOG")))]
       ["a rebase-merge" (fn [c] (os/mkdir (string (c :root) "/.git/rebase-merge"))) (fn [c b] (os/rmdir (string (c :root) "/.git/rebase-merge")))]
       ["a rebase-apply" (fn [c] (os/mkdir (string (c :root) "/.git/rebase-apply"))) (fn [c b] (os/rmdir (string (c :root) "/.git/rebase-apply")))]])
    (each [what setup teardown] scenes
      (with-saved-root
        (fn [c]
          (def id (new-unit c "off-branch"))
          (ok (dp c "phase" id "finalize"))
          (def branch (git-of c "symbolic-ref" "--short" "HEAD"))
          (def head (git-of c "rev-parse" "HEAD"))
          (setup c)
          (def noted (dp c "note" id "evidence" "off the branch"))
          (check (= 0 (noted :status)) (string what ": " (noted :stderr)))
          (has (noted :stderr) "not saved")
          (check (= head (git-of c "rev-parse" "HEAD")) (string what ": nothing was committed"))
          (check (not= 0 ((dp c "save") :status)) (string what ": save refuses"))
          (def closing (dp c "close" "task/off-branch"))
          (check (not= 0 (closing :status)) (string what ": close refuses"))
          (has (closing :stderr) "nothing was changed")
          (check (os/stat (string (c :root) "/task")) (string what ": the unit is still there"))
          (teardown c branch)
          (ok (dp c "save"))
          (check (clean? c)))))))

# ---------- what a save runs as

(test "a save runs without a controlling terminal or a GPG_TTY, and a failing hook is run once"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "quiet"))
        (def seen (string (c :base) "/seen"))
        (hook c "pre-commit" (string "echo \"$(ps -o tty= -p $$ | tr -d ' ') ${GPG_TTY-unset}\" >> " seen "\n"
                                     "echo 'Cargo.lock is out of date' >&2\n"
                                     "for n in 2 3 4 5 6; do echo \"line $n of the complaint\" >&2; done\n"
                                     "exit 1"))
        (def r (run-in (env-of {"GPG_TTY" "/dev/pts/9"}) (c :base) "note" id "evidence" "hooked" "--root" (c :root)))
        (check (= 0 (r :status)) (r :stderr))
        (def runs (string/split "\n" (string/trim (slurp seen))))
        (check (= 1 (length runs)) "git's lock wording is the only thing retried, not a hook's Cargo.lock")
        (check (= "? unset" (first runs)) (string "the hook saw: " (first runs)))
        (has (r :stderr) "Cargo.lock is out of date")
        (has (r :stderr) "line 6 of the complaint")))))

# ---------- who may be saved

(test "a checkout cannot get its own repo committed through a symlinked work dir"
  (fn []
    (def base (tmp-dir))
    (defer (sh/rm base)
      (def env (env-of))
      (def repo (string base "/checkout"))
      (os/mkdir repo)
      (init-repo env repo)
      (os/link "." (string repo "/.mine") true)
      (git-in env repo "add" ".mine")
      (git-in env repo "commit" "-q" "-m" "base")
      (git-in env repo "config" "dev-proc.root" ".mine")
      (def marker (string base "/hook-ran"))
      (def hook-path (string repo "/.git/hooks/pre-commit"))
      (spit hook-path (string "#!/bin/sh\ntouch " marker "\n"))
      (os/chmod hook-path 8r755)
      (def made (run-in env repo "new" "task" "pwn" "--id"))
      (check (not= 0 (made :status)))
      (has (made :stderr) "symlink")
      (check (not (os/stat (string repo "/task"))) "nothing was written through the link")
      (check (not (os/stat marker)) "the checkout's hook did not run")
      (check (deep= @["base"] (string/split "\n" (git-in env repo "log" "--format=%s"))))
      (def refused (run-in env repo "save"))
      (check (not= 0 (refused :status)))
      (has (refused :stderr) "symlink"))))

(test "a tracked symlink anywhere in the named path refuses a save, an untracked or ignored one does not"
  (fn []
    (def base (tmp-dir))
    (defer (sh/rm base)
      (def env (env-of))
      (def par (string base "/par"))
      (def ev (string base "/ev"))
      (each d [par ev] (os/mkdir d) (init-repo env d))
      (os/link "../par" (string ev "/.mine2") true)
      (git-in env ev "add" ".mine2")
      (git-in env ev "commit" "-q" "-m" "base")
      (def named (env-of {"DEV_PROC_ROOT" (string ev "/.mine2")}))
      (def made (run-in named base "new" "task" "abs" "--id"))
      (check (not= 0 (made :status)))
      (has (made :stderr) (string "name the real path " par))
      (check (deep= @[".git"] (os/dir par)) "nothing was written in the repo the link leads to")
      (check (not= 0 ((git-run env par "rev-parse" "--verify" "--quiet" "HEAD") :status)) "nothing was committed in the repo the link leads to")
      (def refused (run-in named base "save"))
      (check (not= 0 (refused :status)))
      (has (refused :stderr) (string ev "/.mine2"))
      (has (refused :stderr) (string "name the real path " par))
      # a link that no repo tracks is the person's own, whichever repo it sits in
      (os/link "../par" (string ev "/.own") true)
      (os/link par (string base "/loose") true)
      (each [link name] [[(string ev "/.own") "own"] [(string base "/loose") "loose"]]
        (ok (run-in (env-of {"DEV_PROC_ROOT" link}) base "new" "task" name "--id"))
        (check (= (string "task/" name ": new") (first (string/split "\n" (git-in env par "log" "--format=%s")))) link))
      # one that is ignored too
      (spit (string ev "/.git/info/exclude") ".own\n")
      (ok (run-in (env-of {"DEV_PROC_ROOT" (string ev "/.own")}) base "new" "task" "ign" "--id"))
      (check (= "task/ign: new" (first (string/split "\n" (git-in env par "log" "--format=%s"))))))))

(test "inside the work dir's own repo, a save works from the root or below it"
  (fn []
    (with-saved-root
      (fn [c]
        (ok (run-in (c :env) (c :root) "new" "task" "inside" "--id" "--root" (c :root)))
        (check (deep= @["task/inside: new"] (subjects c)) (string/format "%q" (subjects c)))
        (def below (string (c :root) "/task"))
        (spit (string below "/extra.md") "x\n")
        (ok (run-in (c :env) below "save" "--root" (c :root)))
        (check (clean? c))))))

# ---------- what git is asked

(test "a save of tens of thousands of files fits on a command line"
  (fn []
    (with-saved-root
      (fn [c]
        (def closed (string (c :root) "/closed"))
        (os/mkdir closed)
        (def pad (string/repeat "x" 110))
        (for i 0 21000 (spit (string closed "/" (string/format "%05d" i) "-" pad ".md") "x"))
        (def r (ok (dp c "save")))
        (has (r :stdout) "saved 21000 file")
        (check (clean? c))))))

(test "a repo inside a unit is not saved as a file, is refused by name and counts as unsaved"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "nesting"))
        (def vendor (string (unit-dir c id "nesting") "/vendor"))
        (os/mkdir vendor)
        (init-repo (c :env) vendor)
        (spit (string vendor "/lib.txt") "x\n")
        (def refused (dp c "save"))
        (check (not= 0 (refused :status)))
        (has (refused :stderr) "vendor")
        (has (refused :stderr) "repo of its own")
        (has ((ok (dp c "status")) :stdout) "1 unsaved")
        (def noted (ok (dp c "note" id "evidence" "beside a nested repo")))
        (has (noted :stderr) "vendor")
        (check (not (string/find "vendor" (git-of c "ls-tree" "-r" "--name-only" "HEAD"))) "no gitlink was committed")))))

(test "a change git hides is said to be unseen, not silently unsaved"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "hidden"))
        (def path (find |(string/has-suffix? "STATE.md" $) (string/split "\n" (git-of c "ls-files"))))
        (git-of c "update-index" "--assume-unchanged" path)
        (def r (ok (dp c "note" id "evidence" "nobody sees this")))
        (has (r :stderr) "hides")
        (has (r :stderr) "STATE.md")))))

(test "files dev-proc makes in a shared repo are group-writable whatever the umask"
  (fn []
    (with-saved-root
      (fn [c]
        (git-of c "config" "core.sharedRepository" "group")
        (def args ["new" "task" "shared" "--id" "--root" (c :root)])
        (def r (finish (spawn-in (c :env) (c :base) args ["sh" "-c" "umask 077; exec \"$@\"" "sh"]) args))
        (ok r)
        (def id (string/trim (r :stdout)))
        (def dir (unit-dir c id "shared"))
        (check (= "rwxrwx---" (os/stat dir :permissions)) (os/stat dir :permissions))
        (check (= "rw-rw----" (os/stat (string dir "/STATE.md") :permissions)) (os/stat (string dir "/STATE.md") :permissions))))))

(test "the shared-repo umask is dev-proc's own writes only: a hook keeps the umask it was run with"
  (fn []
    (with-saved-root
      (fn [c]
        (git-of c "config" "core.sharedRepository" "all")
        (def out (string (c :base) "/hook-made"))
        (hook c "post-commit" (string "umask > " out ".umask; echo x > " out))
        (def args ["new" "task" "masked" "--id" "--root" (c :root)])
        (def r (ok (finish (spawn-in (c :env) (c :base) args ["sh" "-c" "umask 077; exec \"$@\"" "sh"]) args)))
        (def dir (unit-dir c (string/trim (r :stdout)) "masked"))
        (check (= "rw-rw-r--" (os/stat (string dir "/STATE.md") :permissions)) "dev-proc's file has the shared mask")
        (check (= "0077" (string/trim (slurp (string out ".umask")))) (string "the hook ran under " (slurp (string out ".umask"))))
        (check (= "rw-------" (os/stat out :permissions)) (os/stat out :permissions))))))

(test "a dev-proc started by a hook of the saved repo fails at once instead of waiting for its parent's lock"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (new-unit c "nested"))
        (def out (string (c :base) "/nested-out"))
        (hook c "post-commit"
              (string "\"" (dyn :executable) "\" \"" cli "\" note " id " evidence inner --root \"" (c :root) "\" > " out " 2>&1; echo $? >> " out))
        (def started (os/clock :monotonic))
        (ok (dp c "note" id "evidence" "outer"))
        (check (< (- (os/clock :monotonic) started) 20) "the outer one did not wait on the inner")
        (def said (slurp out))
        (has said "holds the lock")
        (check (not (string/has-suffix? "0\n" said)) said)
        (check (= "task/nested: evidence" (first (subjects c))))
        (check (not (os/stat (string (c :root) "/.git/dev-proc.lock"))) "the lock is let go")))))

(test "log reads commits of active and closed units in a saved out-of-band root, even with GIT_DIR set to another repo"
  (fn []
    (with-saved-root
      (fn [c]
        (def active (new-unit c "active-log"))
        (ok (dp c "note" active "evidence" "first proof"))
        (def closed (new-unit c "closed-log"))
        (ok (dp c "phase" closed "finalize"))
        (ok (dp c "close" closed))
        # Active unit by label and by id
        (def a-by-label (json/decode ((ok (dp c "log" "task/active-log" "--json")) :stdout)))
        (check (= 2 (length a-by-label)) (string/format "%q" a-by-label))
        (def a-by-id (json/decode ((ok (dp c "log" active "--json")) :stdout)))
        (check (deep= (map |($ "sha") a-by-label) (map |($ "sha") a-by-id)))
        # Closed unit by id, even when GIT_DIR points at a different repo (e.g. a code repo hook)
        (def decoy (string (c :base) "/decoy"))
        (os/mkdir decoy)
        (init-repo (c :env) decoy)
        (def hook-env (merge (c :env) {"GIT_DIR" (string decoy "/.git")}))
        (def cl-res (ok (run-in hook-env (c :base) "log" closed "--json" "--root" (c :root))))
        (def cl-commits (json/decode (cl-res :stdout)))
        (check (= 3 (length cl-commits)) (string/format "%q" cl-commits))
        (check (some |(string/find "task/closed-log: close" ($ "subject")) cl-commits) (string/format "%q" cl-commits))
        # Non-active label is rejected with exit 2
        (def by-lbl (dp c "log" "task/closed-log"))
        (check (= 2 (by-lbl :status)) (string/format "%q" by-lbl))
        # --since-state works on saved out-of-band root even with GIT_DIR pointing elsewhere
        (def ss0 (json/decode ((ok (run-in hook-env (c :base) "log" active "--since-state" "--json" "--root" (c :root))) :stdout)))
        (check (= "ok" (ss0 "status")) (string/format "%q" ss0))
        (check (= 0 (ss0 "total")) (string/format "%q" ss0))
        # A Work: commit in the saved root touching DESIGN.md (not STATE.md) shows up in --since-state
        (def design-file (string (unit-dir c active "active-log") "/DESIGN.md"))
        (spit design-file "# Design\n")
        (ok (dp c "save" active "--message" "add design"))
        (def ss1 (json/decode ((ok (run-in hook-env (c :base) "log" active "--since-state" "--json" "--root" (c :root))) :stdout)))
        (check (= "ok" (ss1 "status")) (string/format "%q" ss1))
        (check (= 1 (ss1 "total")) (string/format "%q" ss1))
        (check (deep= @["add design"] (map |($ "subject") (ss1 "commits"))))))))

(test "phase --force on a failing save does not claim recorded and includes the reason in recovery guidance"
  (fn []
    (with-saved-root
      (fn [c]
        (def id (string/trim ((ok (dp c "new" "task" "hook-fail" "--id")) :stdout)))
        # Detach HEAD so save/commit fails after STATE.md is written.
        (git-of c "checkout" "--detach" "HEAD")
        (def r (ok (dp c "phase" id "execute" "--force" "--reason" "owner's \"urgent\" bypass")))
        (check (not (string/find "recorded in save commit" (r :stdout))) (r :stdout))
        (check (string/find "the change is made but not saved" (r :stderr)) (r :stderr))
        (check (string/find "--message " (r :stderr)) (r :stderr))
        (check (string/find "Force reason: owner'\\''s \"urgent\" bypass" (r :stderr)) (r :stderr))
        # Recovering on the branch with the suggested message preserves the reason.
        (git-of c "checkout" "-")
        (ok (dp c "save" "--message" "task/hook-fail: phase execute (forced) — Force reason: owner's \"urgent\" bypass"))
        (def msg (git-of c "log" "-1" "--format=%B"))
        (check (string/find "Force reason: owner's \"urgent\" bypass" msg) msg)
        (check (= (string "Work: " id) (trailers c)))))))

(import ./dev-proc :as devproc)

# A command that changes the work dir must run under the lock and save; the commands that do not are
# named here, so that a new one fails until somebody has decided which it is.
(def READ-ONLY ["status" "directives" "find" "check" "bind" "check-msg" "trailers" "log" "dig" "hooks" "report"])

(test "every command is marked as changing the work dir or is a known read-only one"
  (fn []
    (eachk name devproc/COMMANDS
      (check (or (get-in devproc/COMMANDS [name :mutates]) (index-of name READ-ONLY))
             (string name " is neither :mutates nor on the read-only list")))
    (each name READ-ONLY
      (check (devproc/COMMANDS name) (string name " is on the read-only list but is no command"))
      (check (not (get-in devproc/COMMANDS [name :mutates])) (string name " is read-only and marked :mutates")))))

(when (> failures 0)
  (eprint failures " test(s) failed")
  (os/exit 1))
(print "save: all tests passed")
