#!/usr/bin/env chirp
# Run: chirp checkout.test.janet   (exits non-zero on failure)
(import spork/sh)
(import ./checkout :as c)

# The person's own git config (a hostile or merely different one) must not decide what these see.
(os/setenv "GIT_CONFIG_GLOBAL" "/dev/null")
(os/setenv "GIT_CONFIG_NOSYSTEM" "1")

(var failures 0)

(defn test [name thunk]
  (def r (protect (thunk)))
  (unless (r 0)
    (++ failures)
    (eprint "FAIL " name ": " (string (r 1)))))

(defn eq [actual expected &opt note]
  (unless (deep= actual expected)
    (error (string (or note "") " expected " (string/format "%q" expected) " got " (string/format "%q" actual)))))

(test "normalize folds . and .. and doubled slashes"
  (fn []
    (eq (c/normalize "/a//b/./c/../d") "/a/b/d")
    (eq (c/normalize "a/../../b") "../b")
    (eq (c/normalize "") ".")))

(test "rel and inside? tell what lies under a top"
  (fn []
    (eq (c/rel "/r" "/r/a/b") "a/b")
    (eq (c/rel "/r/a" "/r/b") "../b")
    (eq (c/inside? "/r" "/r/a") true)
    (eq (c/inside? "/r" "/rr/a") false)))

(test "dirname of a top-level entry is the root"
  (fn []
    (eq (c/dirname "/a/b") "/a")
    (eq (c/dirname "/a") "/")))

(def dir (string (sh/exec-slurp "mktemp" "-d")))
(spit (string dir "/doc.md") "hello")
(os/mkdir (string dir "/sub"))
(os/symlink (string dir "/doc.md") (string dir "/link.md"))
(spit (string dir "/big.md") (string/repeat "x" (+ 1 c/MAX-DOC-BYTES)))

(test "a regular file within the cap is readable"
  (fn []
    (eq (c/refusal (string dir "/doc.md") :file) nil)
    (eq (c/read-doc (string dir "/doc.md")) "hello")))

(test "a missing entry, a link, a wrong kind and a big file are refused"
  (fn []
    (eq (c/refusal (string dir "/none") :file) c/NO-FILE)
    (eq (c/refusal (string dir "/link.md") :file) c/LINK)
    (eq (c/refusal (string dir "/sub") :file) "is a directory, not a file")
    (eq (c/refusal (string dir "/big.md") :file) c/TOO-LARGE)))

(test "a directory may be entered, a file may not"
  (fn []
    (eq (c/refusal (string dir "/sub") :directory) nil)
    (eq (c/refusal (string dir "/doc.md") :directory) "is a file, not a directory")))

(test "a file past what is left of the budget is refused"
  (fn [] (eq (c/refusal (string dir "/doc.md") :file 2) c/OVER-BUDGET)))

(test "read-doc raises why it did not read, and charges the budget for what it did"
  (fn []
    (def budget @{:left 100})
    (c/read-doc (string dir "/doc.md") budget)
    (eq (budget :left) 95)
    (def r (protect (c/read-doc (string dir "/link.md"))))
    (eq r [false (string "not read: " c/LINK)])))

(test "git reports a repo's top and what it ignores"
  (fn []
    (eq (c/repo-top dir) nil)
    (os/execute ["git" "-C" dir "init" "-q"] :p)
    (spit (string dir "/.gitignore") "doc.md\n")
    (eq (c/repo-top dir) (os/realpath dir))
    (eq (c/ignored? dir "doc.md") true)
    (eq (c/ignored? dir "big.md") false)))

(test "try-git is empty where git fails, git raises"
  (fn []
    (eq (c/try-git ["rev-parse" "no-such-ref"] dir) "")
    (eq (first (protect (c/git ["rev-parse" "no-such-ref"] dir))) false)))

(sh/rm dir)

(when (> failures 0)
  (eprint failures " test(s) failed")
  (os/exit 1))
(print "checkout: all tests passed")
