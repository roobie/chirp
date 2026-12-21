# How a command line splits into positionals and options, for the commands that run it and for the
# completion that reads half of one: one reading, so the two cannot disagree on what a word is.

# Reads `words` as the options and positionals of a command. `flags` maps each option name to
# {:arity :boolean|:value|:repeatable}; `accepted` lists the names this command takes. Gives
#   @{:pos [positionals]
#     :flags {name true | value | [values]}   a flag given as --name=value or --name value
#     :pending name       the flag the last word still has to give a value to, if any
#     :options? bool      false once a bare -- has ended the options
#     :problems [[:unknown name] | [:twice name]]}
# and never fails: reporting what is wrong is the caller's.
(defn read-words [flags accepted words]
  (def read @{:pos @[] :flags @{} :pending nil :options? true :problems @[]})
  (defn give [key value]
    (def given (read :flags))
    (if (= ((flags key) :arity) :repeatable)
      (put given key (array/push (or (given key) @[]) value))
      (do
        (when (given key) (array/push (read :problems) [:twice key]))
        (put given key value))))
  (each w words
    (cond
      (read :pending) (do (give (read :pending) w) (put read :pending nil))
      (or (not (read :options?)) (not (string/has-prefix? "--" w))) (array/push (read :pos) w)
      (= w "--") (put read :options? false)
      (let [s (string/slice w 2)
            eq (string/find "=" s)
            key (if eq (string/slice s 0 eq) s)]
        (cond
          (not (index-of key accepted)) (array/push (read :problems) [:unknown key])
          (= ((flags key) :arity) :boolean) (put (read :flags) key true)
          eq (give key (string/slice s (+ eq 1)))
          (put read :pending key)))))
  read)
