#!/usr/bin/env chirp
# Run: chirp prose.test.janet   (exits non-zero on failure)
(import spork/sh)
(import spork/path)
(import ./checkout :as c)
(import ./prose :as p)

(var failures 0)

(defn test [name thunk]
  (def r (protect (thunk)))
  (unless (r 0)
    (++ failures)
    (eprint "FAIL " name ": " (string (r 1)))))

(defn eq [actual expected &opt note]
  (unless (deep= actual expected)
    (error (string (or note "") " expected " (string/format "%q" expected) " got " (string/format "%q" actual)))))

(def fence (string/repeat "`" 3))

(test "a fenced block is a code block"
  (fn [] (eq (p/code-block? (string "text\n" fence "janet\n(+ 1 2)\n" fence "\n")) true)))

(test "an indented tilde fence is a code block"
  (fn [] (eq (p/code-block? "text\n  ~~~\ncode\n  ~~~\n") true)))

(test "a fence mid-line is inline code, not a block"
  (fn [] (eq (p/code-block? (string "write " fence " to open a block\n")) nil)))

(test "prose has no code block"
  (fn [] (eq (p/code-block? "Why this exists.\n") nil)))

(test "three numbered lines are steps"
  (fn [] (eq (p/steps? "1. one\n2. two\n3. three\n") true)))

(test "steps may use ) and indentation"
  (fn [] (eq (p/steps? "intro\n  1) one\n  2) two\n  3) three") true)))

(test "two numbered lines are not steps"
  (fn [] (eq (p/steps? "1. one\n2. two\n") false)))

(test "numbers out of order are not steps"
  (fn [] (eq (p/steps? "1. one\n3. three\n2. two\n") false)))

# ---- refs, against throwaway repos

(defn temp-dir [] (os/realpath (string (sh/exec-slurp "mktemp" "-d"))))
(defn git! [dir & args] (os/execute ["git" "-C" dir ;args] :px))

(def top (temp-dir))
(def outside (temp-dir))
(def other (temp-dir))
(def gitconfig (string (temp-dir) "/gitconfig"))

(git! top "init" "-q")
(git! other "init" "-q")
(os/mkdir (string top "/src"))
(spit (string top "/src/a.janet") "(defn alpha [] 1)\n(def mod::item 2)\n")
(spit (string top "/.gitignore") "ignored.txt\n")
(spit (string top "/ignored.txt") "alpha\n")
(spit (string top "/big.txt") (string/repeat "x" (+ 1 c/MAX-DOC-BYTES)))
(spit (string outside "/target.txt") "alpha\n")
(os/symlink (string outside "/target.txt") (string top "/link.txt"))
(os/mkdir (string other "/lib"))
(spit (string other "/lib/x.janet") "(defn beta [] 2)\n")
(git! top "config" "--file" gitconfig "dev-proc-repo.other.path" other)
(git! top "config" "--file" gitconfig "dev-proc-repo.self.path" top)
(git! top "config" "--file" gitconfig "dev-proc-repo.notatop.path" (string other "/lib"))
(os/setenv "GIT_CONFIG_GLOBAL" gitconfig)

(defn problem [ref] (p/ref-problem (p/ref-env top true) top ref))

(test "a ref to an existing file resolves"
  (fn [] (eq (problem "src/a.janet") nil)))

(test "a ref whose symbol is in the file resolves"
  (fn [] (eq (problem "src/a.janet#alpha") nil)))

(test "a missing file is named"
  (fn [] (eq (problem "src/b.janet") "ref src/b.janet: file not found")))

(test "a symbol absent from the file is named"
  (fn [] (eq (problem "src/a.janet#beta") "ref src/a.janet#beta: \"beta\" not found in src/a.janet")))

(test "a symbol is matched as a whole word"
  (fn [] (eq (problem "src/a.janet#alph") "ref src/a.janet#alph: \"alph\" not found in src/a.janet")))

(test "a qualified symbol needs each of its parts"
  (fn []
    (eq (problem "src/a.janet#mod::item") nil)
    (eq (problem "src/a.janet#mod::other") "ref src/a.janet#mod::other: \"other\" not found in src/a.janet")))

(test "a symbol on a directory is refused"
  (fn [] (eq (problem "src#x") "ref src#x: symbol given for a directory")))

(test "a git-ignored file's symbol is not checked"
  (fn [] (eq (problem "ignored.txt#alpha") "ref ignored.txt#alpha: is git-ignored or in the git dir, so the symbol is not checked")))

(test "a file in the git dir is not read"
  (fn [] (eq (problem ".git/config#core") "ref .git/config#core: is git-ignored or in the git dir, so the symbol is not checked")))

(test "a file over the size cap is not read"
  (fn [] (eq (problem "big.txt#x") "ref big.txt#x: too large to check the symbol")))

(test "a link leaving the repo is not followed"
  (fn [] (eq (problem "link.txt#alpha") "ref link.txt#alpha: lies outside the repo, so the symbol is not checked")))

(test "an absolute ref is taken from the repo top"
  (fn []
    (eq (problem "/src/a.janet#alpha") nil)
    (eq (problem "/src/none.janet") "ref /src/none.janet: file not found")))

(test "a ref is resolved against the base of its doc"
  (fn [] (eq (p/ref-problem (p/ref-env top true) (string top "/src") "a.janet#alpha") nil)))

(test "a ref naming a mapped repo resolves in that repo"
  (fn []
    (eq (problem "other:lib/x.janet#beta") nil)
    (eq (problem "other:lib/x.janet#alpha") "ref other:lib/x.janet#alpha: \"alpha\" not found in lib/x.janet")
    (eq (problem "other:lib/none.janet") "ref other:lib/none.janet: file not found")))

(test "a ref naming the checkout it runs in resolves there"
  (fn [] (eq (problem "self:src/a.janet#alpha") nil)))

(test "a ref naming an unmapped repo says how to map it"
  (fn []
    (eq (problem "nobody:src/a.janet")
        "ref nobody:src/a.janet: no repo nobody is configured; set git config --global dev-proc-repo.nobody.path <checkout>")))

(test "a mapping that is not a checkout's top is a problem"
  (fn []
    (eq (problem "notatop:x")
        (string "ref notatop:x: dev-proc-repo.notatop.path is " other "/lib, which is not the top of a git checkout"))))

(test "a mapping in the checkout's own git config is ignored"
  (fn []
    (git! top "config" "--local" "dev-proc-repo.local.path" other)
    (eq (problem "local:lib/x.janet#beta")
        "ref local:lib/x.janet#beta: no repo local is configured; set git config --global dev-proc-repo.local.path <checkout>")))

(each d [top outside other (path/dirname gitconfig)] (sh/rm d))

# ---- the module loads from an absolute path, as another skill loads it, through a link to its dir

(def scripts (path/dirname (os/realpath (dyn *current-file*))))
(def link-dir (temp-dir))
(def linked (string link-dir "/dev-proc-link"))
(os/symlink scripts linked)
(import* (string linked "/prose.janet") :as "loaded")

(test "import* loads it from an absolute path with its extension"
  (fn [] (eq (loaded/steps? "1. a\n2. b\n3. c\n") true)))

(os/rm linked)
(sh/rm link-dir)

(when (> failures 0)
  (eprint failures " test(s) failed")
  (os/exit 1))
(print "prose: all tests passed")
