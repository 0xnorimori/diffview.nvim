---
description: Address open review comments left in nvim (nrev)
---

Review comments live in a per-repo SQLite DB owned by the `nrev` CLI
(shipped inside the diffview.nvim plugin at `bin/nrev`; use plain `nrev`
if it is on PATH, otherwise `~/develop/norimori/ggfarmco/diffview.nvim/bin/nrev`).

1. Run `nrev list --json --status open` from the repo root.
2. If the list is empty, say so and stop.
3. Handle each comment by `type`:
   - `issue`, `suggestion`: change the code at `file` lines
     `line_start`-`line_end`. `line_text` is a snapshot of the commented
     line — if line numbers have drifted, locate the spot by content.
   - `question`: answer it with `nrev reply <id> --text "<answer>"` and
     leave it open; only change code if the answer requires it.
   - `note`, `praise`: no action needed.
4. Comments with `"side":"old"` reference the OLD revision in `rev` — their
   line numbers point into that blob, not the working tree. To see that
   blob, run `git show <rev>:<file>` for commit revs, or `git show
   :0:<file>` for stage revs (`rev` already contains the colons, so don't
   add another one before `<file>`), and locate the current equivalent code
   by `line_text`/context before editing. Never apply old-blob line numbers
   to the current file.
5. After addressing a comment run:
   `nrev resolve <id> --note "<one line: what was done or the answer>"`
6. Never resolve a comment you did not address. If you disagree or need an
   answer from the user, leave it open and say why under it:
   `nrev reply <id> --text "<why, or your question>"`. Lines in `replies`
   (author `user` / `agent`) are the thread so far; read them first.
7. Finish with a short summary: one line per comment, id + what happened.
