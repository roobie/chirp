# The owner's directives channel: one file that dert appends to and dev-proc only reads. Everything
# in it is untrusted, since either coding user can write it, so this module is strict about the path
# to the file, about its bytes and about each line. What a directive means for a unit or backlog item
# (its state) is derived here from facts the caller looks up, so the rules stay apart from the
# checkout, git and the documents.
(import spork/json)

(def- b32 ~(+ (range "AZ") (range "27")))

(def id-peg
  "A directive's id: O- (owner order) and 16 base32 chars, like the other dev-proc ids."
  (peg/compile ~(* "O-" (16 ,b32) -1)))

(def- target-peg (peg/compile ~(* (<- (set "UB")) "-" (16 ,b32) -1)))
(def- by-peg (peg/compile ~(* (between 1 32 (+ (range "az" "AZ" "09") (set "-_"))) -1)))
(def- digits-peg (peg/compile ~(* (between 1 9 (range "09")) -1)))

(def LINE-CAP
  "The longest line read, in bytes before it is decoded: dert never writes a longer one."
  8192)

(def TEXT-CAP "The longest note or reason, in bytes." 4096)
(def FILE-CAP "The largest file read, in bytes; owner directives are few." (* 1024 1024))

(def SETTING "dev-proc.directives")

(defn- control? [c] (or (< c 32) (= c 127)))

(defn- plain?
  "Whether `s` is a string with no control character: what a field that is printed raw may hold."
  [s]
  (and (string? s) (not (some control? s))))

(defn- printable?
  "Whether `s` is a string with at least one printable non-space byte (so collapsing control chars and
  whitespace still leaves text)."
  [s]
  (and (string? s) (truthy? (some |(and (> $ 32) (not= $ 127)) s))))

(def VERBS
  "What each verb takes: the kinds of target it acts on (U unit, B backlog item), and its payload fields
  beyond verb, on and checkout, each a check, with :optional for one that may be absent."
  (let [text (fn [v] (and (string? v) (<= (length v) TEXT-CAP)))
        reason (fn [v] (and (text v) (printable? v)))
        number? (fn [v] (or (nil? v) (and (string? v) (peg/match digits-peg v))))]
    {"phase" {:on "U" :fields {"from" {:check (fn [v] (and (plain? v) (<= (length v) 32)))}
                               "to" {:check |(and (string? $) (index-of $ ["initialize" "execute" "finalize"]))}}
              :supersedes "phase"}
     "note" {:on "UB" :fields {"text" {:check text}}}
     "priority" {:on "B" :fields {"from" {:check number?} "to" {:check number?}} :supersedes "priority"}
     "drop" {:on "B" :fields {"why" {:check text :optional true}}}
     "hold" {:on "UB" :fields {"reason" {:check reason}} :supersedes "gate"}
     "release" {:on "UB" :fields {"from" {:check |(= $ "owner")}} :supersedes "gate"}}))

(def SKIP-WORDS
  "Why a line is skipped, in the order they are reported."
  [[:torn "torn"] [:malformed "malformed"] [:wrong-typed "wrong-typed"] [:over-long "over-long"]
   [:duplicate "second directive for an id"] [:early "lifecycle before its directive"]])

(defn escape
  "`s` with control characters written out, and quotes and backslashes backslashed, so that what a line
  says cannot move the cursor, fake a line or close the quotes it is printed in."
  [s]
  (def out @"")
  (each c s
    (cond
      (control? c) (buffer/push out (string/format "\\x%02x" c))
      (or (= c (chr "\"")) (= c (chr "\\"))) (buffer/push out "\\" (string/from-bytes c))
      (buffer/push-byte out c)))
  (string out))

# ---------- the lines

(defn- payload-of
  "The payload of a directive line checked against its verb, or nil when it does not fit. Only the
  fields the verb has are kept."
  [verb spec p]
  (def kept @{})
  (var ok true)
  (eachp [name f] (spec :fields)
    (def v (get p name))
    (unless (and (nil? v) (f :optional))
      (unless ((f :check) v) (set ok false)))
    (put kept name v))
  (when ok (table/to-struct kept)))

(defn- directive-of
  "The directive a line says, or nil when its shape is wrong."
  [line n]
  (def p (get line "payload"))
  (def verb (get p "verb"))
  (def spec (and (string? verb) (VERBS verb)))
  (def on (get p "on"))
  (def target (and (string? on) (peg/match target-peg on)))
  (def checkout (get p "checkout"))
  (when (and spec target (string/find (target 0) (spec :on))
             (plain? checkout) (string/has-prefix? "/" checkout) (<= (length checkout) 4096))
    (when-let [fields (payload-of verb spec p)]
      @{:id (line "target") :time (line "time") :by (line "by") :verb verb :on on :checkout checkout
        :payload fields :index n :withdrawn false})))

(defn- line-reason
  "How a decoded line is judged: [:directive d], [:lifecycle id], or [:wrong-typed]."
  [line n]
  (def shaped
    (and (dictionary? line)
         (string? (line "time")) (<= (length (line "time")) 40)
         (string? (line "by")) (peg/match by-peg (line "by"))
         (string? (line "target")) (peg/match id-peg (line "target"))
         (dictionary? (line "payload"))))
  (cond
    (not shaped) [:wrong-typed]
    (= (line "kind") "directive") (if-let [d (directive-of line n)] [:directive d] [:wrong-typed])
    (and (= (line "kind") "lifecycle") (= (get-in line ["payload" "state"]) "withdrawn")) [:lifecycle (line "target")]
    [:wrong-typed]))

(defn parse
  "The directives in the text of a channel file, in file order, as {:directives [...] :skipped @{reason
  count}}. A line that cannot count is skipped and counted, and never hides the others: an unfinished
  last line, one over the cap, one that is not JSON or not shaped right, a second directive for an id
  (the first defines it) and a lifecycle line before its directive. Blank lines are the writers' framing."
  [text]
  (def directives @[])
  (def by-id @{})
  (def skipped @{})
  (defn skip [reason] (put skipped reason (inc (get skipped reason 0))))
  (def lines (string/split "\n" text))
  (loop [[n raw] :pairs lines :when (not (empty? raw))]
    (cond
      (= n (dec (length lines))) (skip :torn)
      (> (length raw) LINE-CAP) (skip :over-long)
      (let [[ok line] (protect (json/decode raw false true))]
        (if-not ok
          (skip :malformed)
          (let [[kind what] (line-reason line n)]
            (case kind
              :directive (if (by-id (what :id)) (skip :duplicate)
                           (do (put by-id (what :id) what) (array/push directives what)))
              :lifecycle (if-let [d (by-id what)] (put d :withdrawn true) (skip :early))
              (skip :wrong-typed)))))))
  {:directives directives :skipped skipped})

(defn skipped-summary
  "\"3 lines skipped (1 torn, 2 malformed)\", or nil when none was."
  [skipped]
  (def parts (seq [[reason word] :in SKIP-WORDS :when (skipped reason)] (string (skipped reason) " " word)))
  (unless (empty? parts)
    (string (sum (values skipped)) " line" (if (= 1 (sum (values skipped))) "" "s") " skipped (" (string/join parts ", ") ")")))

# ---------- the path to the file

(def- SETUP
  {:system "owner setup step 1: make the folders above the channel sticky or closed to group and others"
   :folder "owner setup step 2: install the channel folder, owned by the owner, mode 0750, in the shared group"
   :file "owner setup step 3: install the file, owned by the owner, in its folder's group, mode 0660"})

(defn path-problem
  "Why the channel file is not trusted, or nil. `entries` are what the folders down from / and then the
  file are ({:path :uid :user :gid :perm :kind}, :kind being :directory, :file or :other). Like
  OpenSSH's safe_path, in two parts: folders owned by root and closed to group and others, down to the
  first folder that is not root's, whose owner is the expected one; and from there down, every folder
  is root's or that owner's, and closed to group and others unless sticky. The channel folder and the
  file are that owner's, and the file is a regular one of the channel folder's group, mode 0660: the
  group is whatever the owner's setup gave the folder, so there is none to configure here."
  [entries]
  (def channel (get entries (- (length entries) 2)))
  (def folders (slice entries 0 -3))
  (def file (last entries))
  (var owner nil)
  (var problem nil)
  (defn fail [e why step]
    (unless problem (set problem (string (e :path) " " why " (" (SETUP step) ")"))))
  (defn open? [e] (not= 0 (band (e :perm) 8r022)))
  (each e folders
    (cond
      (not= (e :kind) :directory) (fail e "is not a folder" :folder)
      (and (nil? owner) (= 0 (e :uid))) (when (open? e) (fail e "is root's but open to group or others" :system))
      (do
        (when (nil? owner) (set owner (e :uid)))
        (unless (or (= 0 (e :uid)) (= owner (e :uid)))
          (fail e (string "is owned by " (e :user) ", neither root nor the owner") :system))
        (when (and (open? e) (= 0 (band (e :perm) 8r1000)))
          (fail e "is writable by group or others and not sticky, so a user could rename what is below it" :system)))))
  (when (nil? owner) (set owner (channel :uid)))
  (cond
    (not= (channel :kind) :directory) (fail channel "is not a folder" :folder)
    (not= owner (channel :uid)) (fail channel (string "is owned by " (channel :user) ", not the owner") :folder)
    (and (open? channel) (= 0 (band (channel :perm) 8r1000)))
    (fail channel "is writable by group or others and not sticky" :folder))
  (cond
    (not= (file :kind) :file) (fail file "is not a regular file" :file)
    (not= owner (file :uid)) (fail file (string "is owned by " (file :user) ", not the owner") :file)
    (not= (channel :gid) (file :gid)) (fail file "is not of its folder's group" :file)
    (not= 8r660 (band (file :perm) 8r7777)) (fail file (string "has mode " (string/format "%o" (file :perm)) ", not 660") :file))
  problem)

(defn- prefixes
  "\"/\" and every path down to `p` (an absolute path)."
  [p]
  (def out @["/"])
  (var at "")
  (each part (string/split "/" p)
    (unless (empty? part)
      (set at (string at "/" part))
      (array/push out at)))
  out)

# dev-proc.janet's run-git is not used for this: it runs git only, and dev-proc.janet imports this
# module, so it cannot be imported back. What runs here is stat, sh (dd) and id, whose output is
# small or capped by dd itself.
(defn- capture
  "The exit code and stdout of `argv`, within 10 seconds."
  [argv]
  (def p (os/spawn argv :p {:out :pipe :err :pipe}))
  (def [out] (try (ev/with-deadline 10 (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
               ([_] (os/proc-kill p) [""])))
  [(os/proc-wait p) (string (or out ""))])

(defn- stat-entry [line path]
  (def [uid gid perm id user kind] (string/split "|" line))
  {:path path :uid (scan-number uid) :gid (scan-number gid) :perm (scan-number (string "8r" perm))
   :id id :user user
   :kind (case kind "directory" :directory "regular file" :file "regular empty file" :file :other)})

(defn inspect
  "What `path-problem` takes for the real path of the file `file`: [entries nil], or [nil why] when it
  does not exist. One `stat` run, so a swap between two cannot show two different trees; the entries
  hold each one's device and inode as :id."
  [file]
  (def [ok real] (protect (os/realpath file)))
  (unless ok
    (def folder-ok (first (protect (os/realpath (string/join (slice (string/split "/" file) 0 -2) "/")))))
    (break [nil (string file " does not exist (" (SETUP (if folder-ok :file :folder)) ")")]))
  (def paths (prefixes real))
  (def [code out] (capture ["stat" "-c" "%u|%g|%a|%d:%i|%U|%F" "--" ;paths]))
  (def lines (string/split "\n" (string/trim out)))
  (if (and (= code 0) (= (length lines) (length paths)))
    [(map stat-entry lines paths) nil]
    [nil (string real " cannot be examined")]))

# ---------- reading it

(def- READER
  ``cd -P -- "$1" || exit 96
  [ "$(stat -c %d:%i .)" = "$2" ] || exit 97
  [ "$(stat -c '%u|%g|%a|%d:%i' -- "$4")" = "$3" ] || exit 98
  dd if="$4" iflag=nofollow,nonblock,fullblock bs="$5" count=1 status=none
  rc=$?
  [ "$(stat -c '%u|%g|%a|%d:%i' -- "$4")" = "$3" ] || exit 98
  exit $rc``)

(def- READER-EXITS
  {96 "its folder cannot be entered" 97 "its folder was swapped while it was read"
   98 "it was swapped or changed while it was read"})

(defn read-file
  "The bytes of the channel file under `FILE-CAP`: [text nil], or [nil why]. dd opens it with nofollow
  and nonblock from inside its folder (Janet cannot open without following a link, and would block on
  a FIFO), and the folder and the file are pinned by device and inode before and after, so a file
  swapped in meanwhile is caught. `entries` are those the walk accepted."
  [entries]
  (def file (last entries))
  (def folder (get entries (- (length entries) 2)))
  (def [code out]
    (capture ["sh" "-c" READER "sh" (folder :path) (folder :id)
              (string/format "%d|%d|%o|%s" (file :uid) (file :gid) (file :perm) (file :id))
              (last (string/split "/" (file :path))) (string (inc FILE-CAP))]))
  (cond
    (not= code 0) [nil (string (file :path) ": " (get READER-EXITS code "cannot be read"))]
    (> (length out) FILE-CAP) [nil (string (file :path) " is larger than " (div FILE-CAP 1024) " KiB")]
    [out nil]))

(defn load-channel
  "The channel at `file`: {:directives [...] :skipped {...} :owner name} when it can be trusted, or
  {:problem why}. The path walk comes before any byte is read."
  [file]
  (def [entries why] (inspect file))
  (def untrusted (or why (path-problem entries)))
  (if untrusted
    {:problem untrusted}
    (let [[text why] (read-file entries)]
      (if why
        {:problem why}
        (merge (parse text) {:owner ((last entries) :user)})))))

# ---------- state

(def STATES
  "Every state a directive can read, with how it is told in words."
  {:pending "pending" :pending-main "pending (main checkout)" :applied "applied"
   :applied-uncommitted "applied, not committed" :applied-unfinished "applied, not finished"
   :superseded "superseded" :orphaned "orphaned" :elsewhere "elsewhere" :stale "stale"
   :blocked "blocked" :withdrawn "withdrawn" :unknown "unknown"})

(def UNRESOLVED
  "The states that wait on someone: an agent, or the owner."
  [:pending :pending-main :applied-uncommitted :applied-unfinished :unknown :stale :blocked :orphaned :elsewhere])

(defn states
  "[directive state why commit] for each directive, in file order, the first rule that matches winning.
  `world` holds what is looked up outside the channel:
  - :history whether the root has git history;
  - :commit (fn [id]) the commit carrying the directive's trailer, or nil;
  - :mark (fn [d]) :active, :closed or nil: where the whole-line mark of d is, in the target's document;
    or :unknown, when the target is not active and the archive that would hold its mark was not fully read;
  - :why-unknown (fn [d]) what was not read, for an :unknown mark;
  - :gone (fn [on]) whether the item is deleted against HEAD;
  - :checkout the main work tree here, :linked whether this is a linked worktree of it;
  - :orphaned (fn [path]); :why-stale (fn [d]) why the target no longer is what d was issued against, or
    nil; :why-blocked (fn [d]) why the gate refuses a phase directive, or nil."
  [directives world]
  (def drops-claimed @{})
  (def ds (array ;directives))
  (defn later-same [d]
    (when-let [group ((VERBS (d :verb)) :supersedes)]
      (find |(and (> ($ :index) (d :index))
                  (= ((VERBS ($ :verb)) :supersedes) group)
                  (= ($ :on) (d :on)))
            ds)))
  (seq [d :in ds]
    (def commit (when (world :history) ((world :commit) (d :id))))
    (def found ((world :mark) d))
    (def unknown (= found :unknown))
    (def mark (unless unknown found))
    (def pending (if (world :linked) :pending-main :pending))
    (def later (later-same d))
    (cond
      commit [d :applied nil commit]
      (and (not (world :history)) mark (or (not= (d :verb) "drop") (= mark :closed))) [d :applied]
      (and (not (world :history)) mark) [d :applied-unfinished "its item carries the mark but is not archived yet"]
      (and (world :history) (or mark (and (= (d :verb) "drop") (not (drops-claimed (d :on)))
                                          ((world :gone) (d :on)) (not (d :withdrawn)))))
      (do (put drops-claimed (d :on) true)
          [d :applied-uncommitted "the change is in the work tree, to be committed with the Directive: trailer"])
      (d :withdrawn) [d :withdrawn]
      later [d :superseded (string "replaced by " (later :id))]
      (and unknown (= (d :checkout) (world :checkout))) [d :unknown ((world :why-unknown) d)]
      (= (d :checkout) (world :checkout)) (if-let [why ((world :why-stale) d)]
                                            [d :stale why]
                                            (if-let [why ((world :why-blocked) d)] [d :blocked why] [d pending]))
      ((world :orphaned) (d :checkout)) [d :orphaned (string (d :checkout) " is no longer a git checkout")]
      [d :elsewhere (string "waits on " (d :checkout))])))

(defn unresolved? [state] (truthy? (index-of state UNRESOLVED)))

(defn fence-step
  "Advances fenced code block state across one Markdown line (without trailing \\r or \\n).
  `fence` is nil outside a fence, or [byte-char count] inside one. Returns the next fence state.
  Follows CommonMark §4.5: opening and closing fences may be indented 0 to 3 spaces only."
  [fence line]
  (var i 0)
  (def n (length line))
  (while (and (< i n) (< i 3) (= (line i) 32)) (++ i))
  (def c (when (< i n) (line i)))
  (if fence
    (let [[fc fn] fence]
      (if (= c fc)
        (do
          (var j i)
          (while (and (< j n) (= (line j) fc)) (++ j))
          (var k j)
          (while (and (< k n) (or (= (line k) 32) (= (line k) 9))) (++ k))
          (if (and (>= (- j i) fn) (= k n)) nil fence))
        fence))
    (when (or (= c 96) (= c 126))
      (var j i)
      (while (and (< j n) (= (line j) c)) (++ j))
      (when (>= (- j i) 3)
        # Per CommonMark, a backtick info string may not contain backticks (so inline ```code``` is not a fence).
        (unless (and (= c 96) (string/find "`" line j))
          [c (- j i)])))))

(defn marked?
  "Whether the text of a Notes (or legacy Log) section has the whole-line mark of the directive
  `id`: a line outside fenced code blocks that begins `owner (O-…):`, optionally as a list item.
  A bare id in a note, or a mark inside a fenced code block, marks nothing."
  [text id]
  (def head (string "owner (" id "):"))
  (var fence nil)
  (var found false)
  (each raw (string/split "\n" text)
    (when found (break))
    (def line (if (string/has-suffix? "\r" raw) (string/slice raw 0 -2) raw))
    (def next-fence (fence-step fence line))
    (when (and (nil? fence) (nil? next-fence))
      (when (string/has-prefix? head (if (string/has-prefix? "- " line) (string/slice line 2) line))
        (set found true)))
    (set fence next-fence))
  found)

(var- uid nil)

# Janet has no getuid; asked once per run.
(defn- my-uid []
  (or uid (set uid (scan-number (string/trim ((capture ["id" "-u"]) 1))))))

(defn orphaned?
  "Whether `checkout`, which a directive names, is gone as a checkout while the path is the reader's
  own to say so: its nearest folder that exists is owned by the reader and it has no .git folder.
  Only lstat looks, never git, whose config in a planted path it would honour. A checkout of another
  user is not the reader's to call orphaned."
  [checkout]
  (var at checkout)
  (while (and (not= at "/") (nil? (os/lstat at)))
    (set at (string/join (slice (string/split "/" at) 0 -2) "/"))
    (when (empty? at) (set at "/")))
  (and (= (os/lstat at :uid) (my-uid))
       (not= :directory (os/lstat (string checkout "/.git") :mode))))

(defn summary
  "One line saying what the directive `d` asks, its text escaped."
  [d]
  (def p (d :payload))
  (def arrow |(string (or (p "from") "none") " → " (or (p "to") "none")))
  (string (d :verb) " " (d :on)
          (case (d :verb)
            "phase" (string " " (arrow))
            "priority" (string " " (arrow))
            "note" (string " \"" (escape (p "text")) "\"")
            "hold" (string " \"" (escape (p "reason")) "\"")
            "drop" (if (p "why") (string " (" (escape (p "why")) ")") "")
            "")))
