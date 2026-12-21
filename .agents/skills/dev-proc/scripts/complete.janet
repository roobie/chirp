# Shell completion by reading the command tables: `dev-proc --complete <words…>`, the words being the
# command line after the command name up to the cursor, the last being the one under it.
# Nothing here knows a command, a flag or a shell: the tables say what each takes, and `spec` is
#   {:commands {name {:summary :flags [name] :args [kind] :variadic bool :flag-kinds {name kind}}}
#    :flags {name {:arity :boolean|:value|:repeatable :kind kind}}
#    :accepted (fn [command])   the flag names a command takes
#    :values (fn [kind typed])}
# A kind is an array of the strings it takes, a keyword :values answers, or nil for free text; a
# command's :flag-kinds overrides the kind its flags have everywhere else.
# `typed` is what options/read-words made of the line so far, plus the :word under the cursor.
# :values gives [value description] pairs, or :files for a kind the shell completes itself.
(import ./options)

(defn- keep-matching [found word]
  (if (= found :files) found (filter |(string/has-prefix? word ($ 0)) found)))

(defn- of-kind [spec kind typed]
  (cond
    (nil? kind) @[]
    (indexed? kind) (map |[$ ""] kind)
    ((spec :values) kind typed)))

(defn- flag-names [spec command typed]
  (seq [key :in ((spec :accepted) command)
        :let [arity (get-in spec [:flags key :arity])]
        :when (or (= arity :repeatable) (nil? ((typed :flags) key)))]
    [(string "--" key) ""]))

(defn- positional [spec command typed]
  (def kinds (command :args))
  (def at (length (typed :pos)))
  (of-kind spec (get kinds (if (command :variadic) (min at (- (length kinds) 1)) at)) typed))

(defn- complete-command [spec name words]
  (def command (get-in spec [:commands name]))
  (when command
    (def word (last words))
    (def typed (merge (options/read-words (spec :flags) ((spec :accepted) command) (slice words 0 -2))
                      {:word word}))
    (defn flag-values [key value]
      (def kind (or (get-in command [:flag-kinds key]) (get-in spec [:flags key :kind])))
      (keep-matching (if (index-of key ((spec :accepted) command)) (of-kind spec kind (merge typed {:word value})) @[])
                     value))
    (def eq (string/find "=" word))
    (cond
      (typed :pending) (flag-values (typed :pending) word)
      (and (typed :options?) eq (string/has-prefix? "--" word))
      (let [key (string/slice word 2 eq)
            found (flag-values key (string/slice word (+ eq 1)))]
        (if (= found :files)
          :files
          (map |[(string "--" key "=" ($ 0)) ($ 1)] found)))
      (and (typed :options?) (string/has-prefix? "-" word)) (keep-matching (flag-names spec command typed) word)
      (keep-matching (positional spec command typed) word))))

(defn complete
  "The candidates for the last of `words`: an array of [value description], or :files when the shell
  should complete a path. A line that names no command of `spec` has none."
  [spec words]
  (def line (if (empty? words) [""] words))
  (def commands (spec :commands))
  (if (= 1 (length line))
    (keep-matching (seq [name :in (sort (keys commands))] [name (get-in commands [name :summary])]) (first line))
    (or (complete-command spec (first line) (slice line 1)) @[])))
