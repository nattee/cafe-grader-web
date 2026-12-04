# Running an exam from a phone — design (2026-12-04)

## Why

During the 2569-1 exams the instructor ran the contest pages (Manage, Watch,
Viva check) and the user pages from a phone. Five things got in the way. This
change makes those pages usable on a phone and puts a guard on the one
button that can hurt students mid-exam.

## What was found (rendered at 390 px, Chrome mobile emulation, local prod copy)

1. **Pages wider than the phone.** Not the nav bar. Two causes widen the page,
   and the fixed nav bar stretches with it, pushing its menu button off-screen:
   - the button row next to the page title does not wrap (contest Manage page
     948 px wide; Watch, Viva check, problem edit and Graders the same way);
   - wide tables push past the edge (Watch score table 1,588 px, Users list,
     user edit's groups table, Viva check, Problems, Groups, Score and
     Submission reports, Graders, Announcements, Audit log).
2. **Contest Manage buttons** — the same button row as item 1.
3. **Problem order on a phone.** DataTables Responsive puts its ▶ "expand row"
   control into the first visible cell, which is the ⠿ drag-handle cell, so a
   tap there starts a drag and the row never expands. The switches and the
   ↑↓ arrows live in the hidden columns, so they are unreachable on a phone.
4. **Login agreement.** The checkbox is `required`; desktop browsers show their
   own bubble, the phone showed nothing and the Login button did nothing.
5. **Finish open vivas.** Does not delete work: answered sessions go to grading
   as they stand, greeting-only ones are archived. During the exam that cuts
   every student off mid-interview, and a contest viva allows one session a
   day, so none of them can start again without a per-student "Allow another
   attempt".

## Goals / non-goals

- Goal: every page listed in item 1 fits a 390 px phone; tables scroll sideways
  inside their own card instead of widening the page.
- Goal: a mis-tap on Finish open vivas during the exam does nothing.
- Non-goal: redesigning any page for phones (card layouts, hidden columns).
- Anti-goal: anything that changes the desktop layout beyond the button row
  wrapping when the window is narrow; drop-down menus inside tables must not
  get cut off by the new scrolling boxes.

## Approaches

**Finish open vivas during the exam** (instructor's choice, 2026-12-04: B)
- A. Block the button while the contest runs; finish early by editing the stop
  time first. Strongest guard, but takes the tool away.
- **B. Stern confirmation, chosen.** While the contest is running the dialog
  turns red, says how many students are still inside their exam time and
  until when, suggests ending the contest first (set its stop time), and the
  Finish button stays disabled until the contest name is typed. The
  instructor's reasoning: editing the stop time is itself a typed
  confirmation, so typing the name is equivalent and keeps the tool.

**Button rows on phones** (builder's call)
- **Wrap, chosen.** Title on its own line, buttons below, wrapping. Keeps every
  label; costs one or two lines of height.
- Icon-only buttons on phones — compact, but no hover tooltips on a phone.
- Collapse into a "⋯ Actions" menu on phones — hides Finish open vivas behind a
  menu, which is where staff least want to hunt for it.

**Wide tables** (builder's call)
- **Scroll inside the card, chosen**, as `.table-responsive` already does on the
  AI usage page.
- Turn on DataTables Responsive everywhere — changes which columns show, and is
  what caused item 3.

## Decisions

1. **"Running"** means the current time is between the contest start minus the
   longest start offset and the stop time plus the longest extra time, over
   its enrolled users. The enabled flag is ignored (fail toward the cautious
   side). Students "still inside their exam time" are the enrolled users whose
   own window contains now.
2. **Typed confirmation**, extending the site-wide Turbo confirm dialog: the
   confirm message may carry the text to type; the dialog then shows an input,
   keeps Confirm disabled until it matches, and copies the typed text into the
   form's hidden field. Reusable for any other dangerous button.
3. **Server check.** `ContestsController#finish_open_vivas` refuses (warning
   toast, nothing changed) when the contest is running and the posted
   confirmation does not equal the contest name — a page loaded before the
   start, or a crafted request, cannot skip the dialog. Outside the running
   window the button behaves exactly as today. The audit row records that the
   finish happened while the contest was running.
4. **Problem order:** the ▶ control moves to a column of its own; ⠿ only drags.
5. **Login:** the page shows its own red message under the agreement checkbox
   (Thai, next to the Thai label) when Login is pressed without it, on every
   browser. The server-side check is unchanged.
6. Docs in the same commit: `CHANGELOG.md` (Changed / Fixed), a
   `doc/Viva-History.md` entry and the Finish-open-vivas sentence in
   `doc/Viva-Exam.md` (access policy change).

## Left to the builder

- Exactly how each table gets its scrolling box (wrapper in the view vs one
  CSS rule for DataTables), as long as drop-downs in the contest Users and
  Problems tables still open fully on desktop and phone.
- The wording of the dialog and the login message.
- Before/after phone screenshots of each page for the instructor's approval
  before committing; the same probe re-run must show page width = 390 on
  every listed page.
- Out of scope, noted only: the old `/user_admin/:id` "User information" page
  raises a 500 (nil `login`) — separate fix.
