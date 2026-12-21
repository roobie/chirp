# Saving a work dir that is a repo of its own: one commit of exactly the files a command touched, so
# that a unit's last version is in history before it is deleted and nobody has to remember to commit.
# Whether a work dir may be saved at all is decided by the caller; this is only the mechanics, and
# they never push, skip a hook, open an editor or ask a terminal question.
(import ./checkout :prefix "")
(import ./frontmatter :as fm)

# ---------- one dev-proc at a time per repo

# Two commands that change and save at once would read each other's half-written files and race for
# the branch, so each saves under a lock of ours. Waiting is long: the holder is a dev-proc, which
# finishes, or dies and is recognised as gone.
(def- LOCK-WAIT 300)
(def- LOCK-POLL 0.05)
(def- LOCK-FILE "dev-proc.lock")

# A lock file being made, or a reaping guard, that nobody has touched for this long was left by a
# process that died in the middle.
(def- ABANDONED-AFTER 10)

# The runtime has no flock, so liveness is judged from the pid, and only where that can be done
# reliably: the same host and pid namespace, and a /proc that shows the holder's user's processes.
# A lock from anywhere else (hidepid, a container) cannot be judged, so it is taken over only after
# it is this old. A signal releases the lock, so only a kill -9 or a crash leaves one behind.
(def- FOREIGN-AFTER 3600)

# Set, with the lock's path, while this process holds the lock: whatever it starts (a hook of the
# saved repo, say) inherits it, and a dev-proc that would wait for its own parent fails at once.
(def- HELD-VAR "DEV_PROC_LOCK_HELD")

(defn- host-name []
  (def [ok text] (protect (slurp "/proc/sys/kernel/hostname")))
  (or (when ok (fm/some-str (string/trim text))) (os/getenv "HOSTNAME") "unknown"))

(defn- namespace-name [] (let [[ok l] (protect (os/readlink "/proc/self/ns/pid"))] (if ok l "-")))

(defn- user-name [] (string (or (os/stat "/proc/self" :uid) "-")))

# What the lock says of whoever made it.
(defn- identity []
  (string (host-name) " " (namespace-name) " " (user-name) " " (os/getpid) "\n"))

(defn- age-of [path] (when-let [st (os/stat path)] (- (os/time) (st :modified))))

(defn- read-text [path] (let [[ok text] (protect (slurp path))] (when ok (string text))))

# {:host :namespace :user :pid} of whoever made the lock, or nil while it is still being written.
(defn- holder-of [path]
  (when-let [text (read-text path)]
    (def [host namespace user pid] (string/split " " (string/trim text)))
    (when (and host namespace user pid (scan-number pid))
      {:host host :namespace namespace :user user :pid (scan-number pid)})))

# Whether `pid` is gone: /proc does not list it, or, with no /proc, kill says "No such process"
# (not "not permitted", which is a process of another user, alive).
(defn- pid-gone? [pid]
  (if (os/stat "/proc/self")
    (nil? (os/stat (string "/proc/" pid)))
    (= 0 (os/execute ["sh" "-c" "LC_ALL=C kill -0 \"$1\" 2>&1 | grep -q 'No such process'" "sh" (string pid)] :p))))

# Whether /proc lists the processes of other users: with hidepid it does not, and a live holder of
# another user then looks gone.
(defn- others-visible? []
  (def mine (os/stat "/proc/self" :uid))
  (when-let [names (os/dir "/proc")]
    (find |(and (scan-number $) (when-let [uid (os/stat (string "/proc/" $) :uid)] (not= uid mine))) names)))

# Whether the holder's pid can be asked about here: the same host and pid namespace, and either
# the same user or a /proc that shows other users' processes.
(defn- judgeable? [h]
  (and (= (h :host) (host-name)) (= (h :namespace) (namespace-name))
       (or (= (h :user) (user-name)) (and (os/stat "/proc/self") (others-visible?)))))

(defn- stale? [path]
  (if-let [h (holder-of path)]
    (if (judgeable? h)
      (pid-gone? (h :pid))
      (> (or (age-of path) 0) FOREIGN-AFTER))
    (> (or (age-of path) 0) ABANDONED-AFTER)))

# Removes `path` only if it holds `expected`: it is moved aside first, so that of two waiters only
# one gets it. A file that was not the one judged (made in between) is put back, or, when yet
# another took its place, dropped: its maker removes only a file that holds its own token.
(defn- remove-if-holding [path expected]
  (def aside (string path ".gone." (os/getpid)))
  (when ((protect (os/rename path aside)) 0)
    (unless (= (read-text aside) expected) (protect (os/link aside path)))
    (os/rm aside)))

(defn- remove-if-mine [path token]
  (when (= (read-text path) token) (os/rm path)))

# The umask that files made in a shared repo need, set once a command knows its repo. It is applied
# only around dev-proc's own writes, never to the git and hooks it starts, which have their own.
(defn use-mask [mask] (setdyn :dev-proc/mask mask))

# Runs `f`, which writes in the saved root, under that umask, and puts the umask back.
(defn writing [f]
  (if-let [mask (dyn :dev-proc/mask)]
    (let [old (os/umask mask)] (defer (os/umask old) (f)))
    (f)))

# Removes a lock whose holder is gone. Two waiters must not both do it: the second would remove the
# lock the first then made. So it is done under a guard file, and the lock is judged again there. A
# guard that outlived its maker is removed by remove-if-holding, which cannot take a fresh one.
(defn- reap [path]
  (def guard (string path ".reap"))
  (def [ok g] (writing |(protect (os/open guard :wec 8r660))))
  (if ok
    (let [token (string (string/trim (identity)) " " (string/join (map |(string/format "%02x" $) (os/cryptorand 6))) "\n")]
      (:write g token)
      (:close g)
      (defer (remove-if-mine guard token)
        (when (stale? path) (os/rm path))))
    (when (> (or (age-of guard) 0) ABANDONED-AFTER)
      (when-let [text (read-text guard)] (remove-if-holding guard text)))))

(defn- acquire [path me]
  (def deadline (+ (os/clock :monotonic) LOCK-WAIT))
  (while true
    # The e is O_EXCL: only one process makes the file.
    (def [ok f] (writing |(protect (os/open path :wec 8r660))))
    (when ok
      (:write f me)
      (:close f)
      (break))
    (unless (os/lstat path) (error (string "cannot take " path ": " f)))
    (when (stale? path) (reap path))
    (when (>= (os/clock :monotonic) deadline)
      (error (string "another dev-proc has held " path " for over " LOCK-WAIT " s"
                     (if-let [h (holder-of path)] (string " (pid " (h :pid) " on " (h :host) ")") "")
                     "; if it is gone, remove that file")))
    (ev/sleep LOCK-POLL)))

# ---------- git

# The first lines of git's complaint, whole enough to act on: a missing identity comes with the
# command that fixes it.
(def- REASON-LINES 12)

(defn- reason-of [res]
  # Git writes some complaints to stdout; stderr is empty then.
  (def text (if (fm/some-str (fm/jtrim (res 3))) (res 3) (res 1)))
  (def lines (filter fm/some-str (map fm/jtrim (string/split "\n" text))))
  (cond
    (res 2) (string "git's output is " OVER-BUDGET)
    (empty? lines) (string "git exited with code " (res 0))
    (string/join (slice lines 0 (min REASON-LINES (length lines))) "; ")))

# What a save runs git with. Literal pathspecs, because a name from a checkout is a file name, not a
# glob; the C locale, because the lock failure below is recognised by git's words; and, where a hook
# put its own commit's identity in the environment, none of it, as it is not who saves.
(defn- save-env []
  (def env @{"GIT_LITERAL_PATHSPECS" "1" "GIT_TERMINAL_PROMPT" "0" "LC_ALL" "C"})
  (each v ["GIT_GLOB_PATHSPECS" "GIT_NOGLOB_PATHSPECS" "GIT_ICASE_PATHSPECS" "GIT_QUARANTINE_PATH"
           "GIT_AUTHOR_DATE" "GIT_COMMITTER_DATE" "GPG_TTY"]
    (put env v false))
  (when (or (os/getenv "GIT_DIR") (os/getenv "GIT_INDEX_FILE"))
    (each v ["GIT_AUTHOR_NAME" "GIT_AUTHOR_EMAIL" "GIT_COMMITTER_NAME" "GIT_COMMITTER_EMAIL"]
      (put env v false)))
  env)

(defn- git-run [top args &opt extra detached]
  (run-git-clean args top nil (merge (save-env) (or extra {})) detached))

# [git dir, common dir] of the repo at `top`, as real paths; or nil and the reason.
(defn git-dirs [top]
  (def res (git-run top ["rev-parse" "--absolute-git-dir" "--git-common-dir"]))
  (if (= (res 0) 0)
    (let [[dir common] (string/split "\n" (string/trim (res 1)))]
      [[dir (if (string/has-prefix? "/" common) common (pjoin top common))] nil])
    [nil (reason-of res)]))

# Holds the lock of the repo at `top` while `f` runs.
(defn with-lock [top f]
  (def [dirs why] (git-dirs top))
  (unless dirs (error (string "cannot lock " top ": " why)))
  (def path (pjoin (dirs 1) LOCK-FILE))
  (when (= (os/getenv HELD-VAR) path)
    (error (string "this dev-proc was started by one that holds the lock of " (dirs 1) " (from a hook of this repo, say) "
                   "and would wait for it to finish; run it after that one is done")))
  (def me (identity))
  (defn release [] (remove-if-mine path me))
  # A signal skips defer, so it lets go of the lock itself, then ends the process as the signal would.
  (each [sig code] [[:int 130] [:term 143]]
    (os/sigaction sig (fn [] (release) (os/exit code)) true))
  (acquire path me)
  (os/setenv HELD-VAR path)
  (defer (do (os/setenv HELD-VAR nil) (release))
    (f)))

# The umask that gives files and directories made here the group access the repo's
# core.sharedRepository asks for, or nil when it is not shared.
(defn shared-umask [top]
  (def res (git-run top ["config" "--get" "core.sharedRepository"]))
  (when (= (res 0) 0)
    (def v (string/ascii-lower (fm/jtrim (res 1))))
    (cond
      (index-of v ["group" "true" "1"]) 8r007
      (index-of v ["all" "world" "everybody" "2"]) 8r002
      (peg/match ~(* "0" (some (range "07")) -1) v)
      (let [mode (scan-number (string "8r" v))]
        # Directories get x wherever they get r, as git makes them.
        (band 8r777 (bnot (bor mode (brshift (band mode 8r444) 2))))))))

# How long another git's lock on the index or a ref may delay a save. Nothing else is retried: a hook
# that fails or a missing identity would fail again.
(def- GIT-LOCK-WAIT 5)
(def- GIT-LOCK-POLL 0.1)

# Git's own words for a lock it could not take, on a path in the repo or on a ref; a hook's talk of
# some Cargo.lock is not one.
(defn- lock-contention? [dirs res]
  (and (not= (res 0) 0)
       (or (string/find "cannot lock ref" (res 3))
           (and (string/find ".lock': File exists" (res 3))
                (some |(string/find (string "Unable to create '" $ "/") (res 3)) dirs)))))

(defn- git-retrying [top dirs args &opt detached]
  (def deadline (+ (os/clock :monotonic) GIT-LOCK-WAIT))
  (var res (git-run top args nil detached))
  (while (and (lock-contention? dirs res) (< (os/clock :monotonic) deadline))
    (ev/sleep GIT-LOCK-POLL)
    (set res (git-run top args nil detached)))
  res)

# The files under `rels` (as `top` names them) that differ from HEAD or from the index, as [x y path]
# as in `git status --porcelain`, one per untracked file, and a repo of its own as its directory with
# a "/"; or nil and the reason. It takes no lock and runs no fsmonitor hook, so asking costs another
# git nothing.
(defn changes [top rels]
  (def res (git-run top ["-c" "core.fsmonitor=false" "status" "--porcelain=v1" "-z" "--untracked-files=all" "--no-renames" "--" ;rels]
                    {"GIT_OPTIONAL_LOCKS" "0"}))
  (if (= (res 0) 0)
    [(seq [e :in (string/split "\0" (res 1)) :when (> (length e) 3)]
       [(string/slice e 0 1) (string/slice e 1 2) (string/slice e 3)])
     nil]
    [nil (reason-of res)]))

# A subject or trailer value comes from a checkout or a person's words, so it is one line.
(defn single-line [text]
  (string/trim (peg/replace-all '(some (+ (range "\x00\x20") "\x7f")) " " text)))

(defn- message-args [{:subject subject :body body :trailers trailers}]
  # Separate paragraphs: nothing the body says can join the trailer block that ends the message.
  (def block (string/join (map (fn [[k v]] (string k ": " (single-line v))) trailers) "\n"))
  [;(if (empty? (single-line subject)) [] ["-m" (single-line subject)])
   ;(if (fm/some-str body) ["-m" body] [])
   ;(if (empty? block) [] ["-m" block])])

# Why a commit now would land where history cannot find it, or nil: off every branch, or in the middle
# of a rebase or bisect, whose end moves the branch away from it.
(defn- off-branch [top gitdir]
  (cond
    (not= 0 ((git-run top ["symbolic-ref" "-q" "HEAD"]) 0))
    "HEAD is detached, so a save would be off every branch and out of reach once its files are deleted; check out a branch"
    (find |(os/stat (string gitdir "/" $)) ["rebase-merge" "rebase-apply" "BISECT_LOG"])
    "a rebase or a bisect is in progress, and a save would be lost when it ends; finish or abort it first"))

(defn- covers? [rel files]
  (or (= rel ".") (some |(or (= $ rel) (string/has-prefix? (string rel "/") $)) files)))

# The files staged under `rels`, or nil and the reason.
(defn- staged-under [top dirs rels]
  (def res (git-retrying top dirs ["diff" "--cached" "--name-only" "--no-renames" "-z" "--" ;rels]))
  (if (= (res 0) 0)
    [(filter fm/some-str (string/split "\0" (res 1))) nil]
    [nil (string "cannot list what is staged: " (reason-of res))]))

# What git hides of `rels` (assume-unchanged, skip-worktree, ignored), which is why a change there is
# not seen: the names, or nil.
(defn- hidden [top rels]
  (def tagged (git-run top ["ls-files" "-v" "-z" "--" ;rels]))
  (def ignored (git-run top ["ls-files" "-o" "-i" "--exclude-standard" "-z" "--" ;rels]))
  (def out @[])
  (when (= (tagged 0) 0)
    (each e (string/split "\0" (tagged 1))
      (when (and (> (length e) 2) (or (= (e 0) 83) (<= 97 (e 0) 122))) (array/push out (string/slice e 2)))))
  (when (= (ignored 0) 0)
    (each e (string/split "\0" (ignored 1)) (when (fm/some-str e) (array/push out e))))
  (unless (empty? out) out))

# Commits the changes under `rels` and nothing else, so that what others have staged or edited stays as
# it was, index included. `message` is {:subject :body :trailers [[key value]…]}.
# Returns [:clean hidden] when there was nothing to commit (`hidden`: what git hides there, or nil),
# [:saved n] or [:failed reason].
(defn commit [top rels message]
  (def [dirs dirs-why] (git-dirs top))
  (unless dirs (break [:failed (string "cannot find the git dir: " dirs-why)]))
  (when-let [why (off-branch top (dirs 0))] (break [:failed why]))
  (def [found why] (changes top rels))
  (when (nil? found) (break [:failed (string "cannot list the changes: " why)]))
  (when-let [[_ _ path] (find |(string/has-suffix? "/" ($ 2)) found)]
    (break [:failed (string "it holds a git repo of its own at " path ", which cannot be saved as files; move it out or git-ignore it")]))
  (when (empty? found) (break [:clean (hidden top rels)]))
  # Only paths git knows or that exist: adding one that is neither (a unit never saved and moved
  # since) is an error, and the files changed under the others are all there is to add.
  (def names (map |($ 2) found))
  (def added (git-retrying top dirs ["add" "-A" "--" ;(filter |(covers? $ names) rels)]))
  (when (not= (added 0) 0) (break [:failed (string "cannot stage: " (reason-of added))]))
  # What is staged now, not what status listed: a file added and removed again since is no change.
  (def [staged staged-why] (staged-under top dirs rels))
  (unless staged (break [:failed staged-why]))
  (when (empty? staged) (break [:clean nil]))
  # The directories, not the files in them: a long list would not fit the command line.
  (def made (git-retrying top dirs ["commit" "--only" "--no-edit" "--quiet" "--cleanup=whitespace"
                                    ;(message-args message) "--" ;(filter |(covers? $ staged) rels)]
                          true))
  (if (= (made 0) 0)
    [:saved (length staged)]
    # A failure with nothing left staged: another git committed these meanwhile.
    (let [[left] (staged-under top dirs rels)]
      (if (and left (empty? left))
        [:clean nil]
        [:failed (string "cannot commit: " (reason-of made))]))))
