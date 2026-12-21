# Reading a checkout that may not be trusted: paths, bounded file reads and bounded git. What dev-proc
# reads from a work dir and what the prose checks read from a ref's target both go through here, so
# one set of safety rules holds for every reader.
(import ./frontmatter :as fm)

# ---------- paths

(defn normalize [p]
  (def abs? (string/has-prefix? "/" p))
  (def out @[])
  (each seg (string/split "/" p)
    (cond
      (or (= seg "") (= seg ".")) nil
      (= seg "..") (if (and (not (empty? out)) (not= (last out) "..")) (array/pop out) (unless abs? (array/push out "..")))
      (array/push out seg)))
  (def joined (string/join out "/"))
  (if abs? (string "/" joined) (if (empty? joined) "." joined)))

(defn pjoin [& segs] (normalize (string/join (filter |(not= $ "") segs) "/")))

(defn dirname [p]
  (def i (last (string/find-all "/" p)))
  (if (or (nil? i) (= i 0)) "/" (string/slice p 0 i)))

# path.relative for normalized absolute paths
(defn rel [from to]
  (def a (filter |(not= $ "") (string/split "/" from)))
  (def b (filter |(not= $ "") (string/split "/" to)))
  (var i 0)
  (while (and (< i (length a)) (< i (length b)) (= (a i) (b i))) (++ i))
  (string/join [;(map (fn [_] "..") (slice a i)) ;(slice b i)] "/"))

(defn inside? [top p] (let [r (rel top p)] (not (or (= r "..") (string/has-prefix? "../" r)))))

# The real path of `p`, or nil when it cannot be resolved.
(defn real-path [p] (let [[ok r] (protect (os/realpath p))] (when ok r)))

# ---------- bounded reads

# Work dirs arrive in checkouts that may not be trusted, so what is read from one is bounded.
# The limits are constants on purpose: a setting in the checkout would let the checkout lift them.
(def MIB (* 1024 1024))
(def MAX-DOC-BYTES MIB) # one document
(def MAX-RUN-BYTES (* 64 MIB)) # all the documents one command reads
(def NO-FILE "does not exist")
(def LINK "is a symlink")
(def TOO-LARGE (string "larger than " (div MAX-DOC-BYTES MIB) " MiB"))
(def OVER-BUDGET (string "past the " (div MAX-RUN-BYTES MIB) " MiB one command may read"))

# Why `p` may not be read as a document (want :file) or entered as a directory (want :directory), or
# nil. The one check behind every read, write and descent: a symlink would show what is outside the
# checkout, and a huge or endless file (/dev/zero, a fifo) would exhaust memory or hang. It looks at
# the entry itself (lstat), before anything is opened. `left` is the bytes a file may still have.
(defn refusal [p want &opt left]
  (def st (os/lstat p))
  (cond
    # lstat fails alike for a missing entry and for one in a folder that cannot be searched.
    (nil? st) (if (and (os/lstat (dirname p)) (nil? (os/lstat (string (dirname p) "/.")))) "cannot be read" NO-FILE)
    (= (st :mode) :link) LINK
    (not= (st :mode) want) (string "is a " (st :mode) ", not a " (if (= want :file) "file" "directory"))
    (= want :directory) nil
    (> (st :size) MAX-DOC-BYTES) TOO-LARGE
    (and left (> (st :size) left)) OVER-BUDGET))

# Read in chunks: asking for the whole cap at once makes file/read allocate it (1 MiB) for every
# document, however small, and that volume alone drives the collector, whose every pass scans all the
# records already loaded, so loading a big work dir took time with the square of its size.
(def- READ-CHUNK 65536)

# Reads a document of a work dir, or raises "not read: <why>", for a loader to report as a problem.
# The read is capped as well, for a file that grows after it was looked at. A `budget` (@{:left bytes})
# is what the documents one command reads may still use.
(defn read-doc [p &opt budget]
  (when-let [why (refusal p :file (when budget (budget :left)))] (error (string "not read: " why)))
  (def f (let [[ok f] (protect (file/open p :rb))] (when ok f)))
  (unless f (error "not read: cannot be opened"))
  (defer (file/close f)
    (def text @"")
    (while (and (<= (length text) MAX-DOC-BYTES) (file/read f READ-CHUNK text)))
    (when (> (length text) MAX-DOC-BYTES) (error (string "not read: " TOO-LARGE)))
    (when budget (-= (budget :left) (length text)))
    (string text)))

# ---------- git

# Git's output is bounded like the documents of a work dir: a huge blob committed and deleted again
# must not cost its size in memory. Reading stops at `limit` bytes and git is killed.
(def- GIT-CHUNK 65536)

# Reads the stdout of `proc` to its end or past `limit` bytes; returns [text over?].
(defn- read-bounded [proc limit]
  (def buf @"")
  (while (and (<= (length buf) limit) (ev/read (proc :out) GIT-CHUNK buf)))
  (def over (> (length buf) limit))
  # Killed here, not after the reads: git blocks on a full pipe, which would hold the stderr drain open.
  (when over (os/proc-kill proc))
  [(if over nil (string buf)) over])

# Git's stderr is only ever a reason shown to a person, so what is kept of it is short; the rest is
# read and dropped, as git blocks on a full pipe.
(def- STDERR-KEPT 4096)

(defn- read-stderr [stream]
  (def kept @"")
  (def buf @"")
  (while (ev/read stream GIT-CHUNK buf)
    (when (< (length kept) STDERR-KEPT) (buffer/push kept (string/slice buf 0 (min (length buf) (- STDERR-KEPT (length kept))))))
    (buffer/clear buf))
  (string kept))

(var- local-env-names nil)

# What the person's own configuration travels in; git passes these on to its submodules for the same
# reason, so they stay.
(def- KEPT-ENV ["GIT_CONFIG_COUNT" "GIT_CONFIG_PARAMETERS"])

# The environment without what makes git act on another repo than `-C` names: a hook that runs
# dev-proc has GIT_DIR and GIT_INDEX_FILE of the commit in progress. Raises when git's list cannot
# be had, so that no call runs uncleaned.
(defn- clean-env []
  (unless local-env-names
    (def p (os/spawn ["git" "rev-parse" "--local-env-vars"] :p {:out :pipe :err :pipe}))
    (def [out] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
    (unless (= 0 (os/proc-wait p)) (error "git cannot list its local environment variables"))
    (set local-env-names (filter |(and (not= $ "") (not (index-of $ KEPT-ENV)))
                                 (string/split "\n" (string/trim (string (or out "")))))))
  (def env (table/clone (os/environ)))
  (each name local-env-names (put env name nil))
  env)

# `extra` (variable name -> value) on top of `env`; a value of false removes the variable.
(defn- with-extra [env extra]
  (eachp [k v] (or extra {}) (put env k (if (= v false) nil v)))
  env)

(var- setsid-found :unknown)

# Where setsid is, or nil: it runs a command without a controlling terminal.
(defn- setsid-path []
  (when (= setsid-found :unknown)
    (set setsid-found
         (find |(os/stat $) (map |(string $ "/setsid") (string/split ":" (or (os/getenv "PATH") ""))))))
  setsid-found)

# Exit code, stdout, whether the output ran past `limit` bytes (default: what one command may read;
# then the code is -1 and the text empty), and the start of stderr. With `clean` git runs without the
# environment that picks a repo, for a repo other than the one the command runs in, and `extra`
# (variable name -> value) is added to what it runs with. Git never gets a terminal to read from:
# its stdin is closed at once, so a hook or a credential helper ends instead of waiting for a person.
# `detached` also takes away /dev/tty (setsid, where there is one), which a signing prompt would open.
(defn run-git [args dir &opt limit clean extra detached]
  (def res
    (protect
      # With the e flag the options table is also the environment, so its string keys are the variables.
      (let [spawn-opts (merge (if clean (with-extra (clean-env) extra) {}) {:in :pipe :out :pipe :err :pipe})
            argv ["git" "-C" dir ;args]
            p (os/spawn (if (and detached (setsid-path)) [(setsid-path) "-w" ;argv] argv) (if clean :pe :p) spawn-opts)]
        (:close (p :in))
        (def [[o over] err] (ev/gather (read-bounded p (or limit MAX-RUN-BYTES)) (read-stderr (p :err))))
        (def code (os/proc-wait p))
        (if over [-1 "" true err] [code o false err]))))
  # A spawn that fails (argv too long, no git) says why in the stderr slot, as git would have.
  (if (res 0) (res 1) [-1 "" false (string (res 1))]))

(defn run-git-clean [args dir &opt limit extra detached] (run-git args dir limit true extra detached))

(defn git [args dir]
  (def [code out over] (run-git args dir))
  (when over (error (string "git " (string/join args " ") " output is " OVER-BUDGET)))
  (unless (= code 0) (error (string "git " (string/join args " ") " failed")))
  out)

# The output, or "" when git fails; output past the limit raises, as it must not look like none.
(defn try-git [args dir]
  (def [code out over] (run-git args dir))
  (when over (error (string "git " (string/join args " ") " output is " OVER-BUDGET)))
  (if (= code 0) out ""))

# The repo's top, or nil outside a git repo.
(defn repo-top [cwd]
  (def [code out] (run-git ["rev-parse" "--show-toplevel"] cwd))
  (when (= code 0) (fm/jtrim out)))

# fsmonitor is off: a hook it names would run for a question about one path.
(defn ignored? [top p] (= 0 ((run-git ["-c" "core.fsmonitor=false" "check-ignore" "-q" p] top) 0)))
