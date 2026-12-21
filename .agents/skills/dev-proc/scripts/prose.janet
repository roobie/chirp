# The checks a durable doc's prose is held to: it keeps the why and cues the code, so it holds no code
# block and no step-by-step list, and each ref `[repo:]path[#symbol]` it cues still resolves.
# Both return data; what to say about it and which docs are held to it is the caller's.
# Text matching is by hand where the Node original used regexes (Janet has none in core), so each
# helper names the regex it stands for. Only ASCII counts as whitespace.
(import ./frontmatter :as fm)
(import ./checkout :prefix "")

# An occurrence at j is a /^\s*<lit>/m match when only whitespace lies between it and a line start.
(defn- at-line-start-ws? [s j]
  (var k j)
  (var nl false)
  (while (and (> k 0) (fm/ws? (s (- k 1))))
    (-- k)
    (when (or (= (s k) 10) (= (s k) 13)) (set nl true)))
  (or (= k 0) nl))

# ---------- what and how, which belong to code

(defn code-block? [s]
  (some |(at-line-start-ws? s $) (array/concat (string/find-all "```" s) (string/find-all "~~~" s))))

(defn- numbered-line [s j d]
  (def n (length s))
  (when (and (< (+ j 2) n) (= (s j) (+ 48 d)) (or (= (s (+ j 1)) 46) (= (s (+ j 1)) 41)) (= (s (+ j 2)) 32))
    (def e (fm/eol s (+ j 3)))
    (when (and (< e n) (= (s e) 10)) (+ e 1))))

# /^\s*1[.)] .*\n\s*2[.)] .*\n\s*3[.)] /m
(defn steps? [s]
  (def n (length s))
  (var hit false)
  (var i 0)
  (while (and (not hit) (< i n))
    (when (fm/line-start? s i)
      (when-let [a (numbered-line s (fm/skip-ws s i) 1)
                 b (numbered-line s (fm/skip-ws s a) 2)]
        (def k (fm/skip-ws s b))
        (when (and (< (+ k 2) n) (= (s k) 51) (or (= (s (+ k 1)) 46) (= (s (+ k 1)) 41)) (= (s (+ k 2)) 32))
          (set hit true))))
    (++ i))
  hit)

# ---------- refs

# The first part of `sym` ("a::b.c": parts split on "::" and ".") that `text` does not mention as a
# whole word, or nil.
(defn- missing-part [text sym]
  (def parts @[])
  (var start 0)
  (var k 0)
  (while (< k (length sym))
    (cond
      (fm/at? sym k "::") (do (array/push parts (string/slice sym start k)) (+= k 2) (set start k))
      (= (sym k) 46) (do (array/push parts (string/slice sym start k)) (++ k) (set start k))
      (++ k)))
  (array/push parts (string/slice sym start))
  # (^|[^\w$])part($|[^\w$])
  (def edge? (fn [c] (or (nil? c) (not (or (fm/word? c) (= c 36))))))
  (find (fn [part]
          (not (find |(and (edge? (get text (- $ 1))) (edge? (get text (+ $ (length part)))))
                     (string/find-all part text))))
        (filter |(not= $ "") parts)))

# A ref may name its repo, `<repo>:<path>[#symbol]`, so a root shared by several repos holds refs that
# resolve the same from each of them. Each person maps a name to a checkout in their own git config,
# never in a work dir, since a checkout must not choose where dev-proc reads.
(def- repo-name ~(* (+ (range "az" "AZ" "09")) (any (+ (range "az" "AZ" "09") (set "._-")))))
(def- repo-ref-peg (peg/compile ~(* (<- ,repo-name) ":" (<- (some 1)))))

(defn- parse-ref [ref]
  (def [repo target] (or (peg/match repo-ref-peg ref) [nil ref]))
  (def i (string/find "#" target))
  {:repo repo
   :path (if i (string/slice target 0 i) target)
   :sym (if i (string/slice target (+ i 1)) "")})

(defn- repo-key [name] (string "dev-proc-repo." name ".path"))

(defn- common-dir [dir]
  (def [code out] (run-git ["rev-parse" "--path-format=absolute" "--git-common-dir"] dir))
  (when (= code 0) (real-path (fm/jtrim out))))

# What refs resolve in: the top of the repo the command runs in (`git?` says it is a git checkout)
# and the repos its refs name, looked up once each.
(defn ref-env [top git?] @{:top top :git git? :repos @{}})

# The repo a ref names: {:top dir} to resolve it in, or {:problem why}. The repo the command runs in
# is its current checkout, a worktree included, so uncommitted work counts as it does unqualified.
(defn- named-repo [env name]
  (def key (repo-key name))
  (def v (fm/some-str (fm/jtrim (try-git ["config" "--global" "--type=path" "--get" key] (env :top)))))
  (def top (when (and v (string/has-prefix? "/" v)) (repo-top v)))
  (cond
    (nil? v) {:problem (string "no repo " name " is configured; set git config --global " key " <checkout>")}
    (not (string/has-prefix? "/" v)) {:problem (string key " is " v ", not an absolute path or ~/…")}
    (not (and top (= (real-path top) (real-path v))))
    {:problem (string key " is " v ", which is not the top of a git checkout")}
    (and (env :git) (= (common-dir top) (common-dir (env :top)))) {:top (env :top)}
    {:top top}))

(defn- repo-of [env name]
  (def known (env :repos))
  (unless (known name) (put known name (named-repo env name)))
  (known name))

# A ref comes from a record of the checkout, so its symbol is looked up only in a regular file within
# the size cap that really lies inside the repo (a link that stays inside is fine).
(defn- look-up-ref [ref p sym base top]
  (def abs (if (string/has-prefix? "/" p) (pjoin top p) (pjoin base p)))
  (def st (os/stat abs))
  (def real (when st (real-path abs)))
  (def real-top (real-path top))
  (def why (when real (refusal real :file)))
  (cond
    (nil? st) (string "ref " ref ": file not found")
    (empty? sym) nil
    (= (st :mode) :directory) (string "ref " ref ": symbol given for a directory")
    (not (and real real-top (inside? real-top real)))
    (string "ref " ref ": lies outside the repo, so the symbol is not checked")
    (or (index-of ".git" (string/split "/" (rel real-top real))) (ignored? top real))
    (string "ref " ref ": is git-ignored or in the git dir, so the symbol is not checked")
    (= why TOO-LARGE) (string "ref " ref ": too large to check the symbol")
    why (string "ref " ref ": " why ", so the symbol is not checked")
    (let [[ok text] (protect (read-doc real))]
      (if ok
        (when-let [part (missing-part text sym)] (string "ref " ref ": \"" part "\" not found in " p))
        (string "ref " ref ": " text)))))

# Why `ref` of a doc whose project dir is `base` does not resolve, or nil. An unqualified ref resolves
# against `base` and the repo the command runs in; a qualified one against the top of its repo.
(defn ref-problem [env base ref]
  (def {:repo repo :path p :sym sym} (parse-ref ref))
  (def named (when repo (repo-of env repo)))
  (cond
    (nil? named) (look-up-ref ref p sym base (env :top))
    (named :problem) (string "ref " ref ": " (named :problem))
    (look-up-ref ref p sym (named :top) (named :top))))
