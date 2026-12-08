# Work with tool blocks

Tool output stays inside its owning block. Tool output uses bottom continuation controls. Completed thinking uses its margin caret and TAB. Bash and subagent footers, including resumed subagent calls, show live elapsed time and retain Pi's recorded final duration. Arguments and child output fold independently. Completed blocks retain readable content, inert timing, and explicit details after cooling. Tool metadata does not appear on automatic hover. Native control hover is unchanged.

## Sub-features

- `tool-output` displays fake tool output in its tool block.
- `tool-bottom-control` expands and collapses output from its bottom button or left-margin caret.
- `tool-duration` advances live timing and keeps the recorded final value beside output in all fold states and window sizes.
- `tool-run-view` shows a running subagent's task title and agent on one line and its activity, last-activity age, turns, and context on a second. The age becomes a quiet marker after `pilish-subagent-quiet-after-seconds`.
- `tool-fold` toggles output and argument folds independently with native actions.
- `tool-viewport` preserves independent readers and keeps a following window filled above `scroll-margin` as tool output or its timing label changes.
- `tool-point` keeps a reader on surviving text or its mapped section anchor and uses the body start when replacement deletes the text under point.
- `tool-cooling` retains output, literal protection, and inert recorded durations after older blocks cool.
- `tool-other-session` keeps a session's tool blocks when another session's chat is killed.
- `tool-details` exposes a completed tool's timestamp, literal command hint, and recorded execution time through the same inspector as replies and thinking.

## How to get to it (user POV)

- Run a prompt that produces tool output.
- Press `TAB` or `RET` on a bottom output control, or click its left-margin caret. Use the argument-row controls independently.
- Watch `Elapsed` advance during bash or subagent execution, including resumed calls, and change to `Took …` on completion. Live labels use whole seconds below a minute and minutes or hours above it. Resize the frame or show the chat in unequal windows.
- Keep the chat selected at the output tail while its timing row appears and advances. The cursor and viewport stay at the end through the later reply.
- Scroll and recenter the chat in two windows. With a nonzero `scroll-margin`, keep one window following the tail while another expands collapsed output.
- Read text after a live tool block while its output updates.
- Place point inside preview text that a later preview or final result replaces.
- Continue the conversation until older tool blocks cool.
- Open several sessions and close one with `C-x k` in its chat.
- Press `C-h .` on a completed tool for quick help, or `C-c C-p d` in a live chat for selected Help. Saved observers use `M-x pilish-describe-reply`.

## Driving it with Pilish harnesses

Preconditions:

- The Doctor check passed. `RUN_DIR` is a new empty evidence directory.

- **Display output.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-content-tool-output-shown 2>&1 | tee "$RUN_DIR/output.log"`. Record `output.exit`. The fake read result appears inside the owning tool block.
- **Check the block boundary.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-overlay-bounded 2>&1 | tee "$RUN_DIR/boundary.log"`. Record `boundary.exit`. The later assistant reply remains outside the tool overlay.
- **Exercise folds and cooling.** Run `G1_CAPTURE="$RUN_DIR/tool-capture" ./test/run-gui-tests.sh --headless pilish-gui-test-large-arguments-scroll-and-cool 2>&1 | tee "$RUN_DIR/cooling.log"`. Record `cooling.exit`. The trace contains native `TAB`, scroll, and recenter commands. The final state retains bounded arguments, child output, and cold literal guards.
- **Check child controls.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-output-button-keyboard-child 2>&1 | tee "$RUN_DIR/child.log"`. Record `child.exit`. Native `TAB` changes child output without changing its argument fold.
- **Exercise bottom controls.** Run `G1_CAPTURE="$RUN_DIR/bottom-controls" ./test/run-gui-tests.sh --headless pilish-gui-test-tool-toggle-expand-collapse-cycle 2>&1 | tee "$RUN_DIR/bottom-controls.log"`. Record `bottom-controls.exit`. Native `TAB`, `RET`, and margin clicks toggle the bottom output controls. A margin click and `TAB` toggle completed thinking without a footer control. Cold output keeps one inert continuation and drops active `Show less` text.
- **Observe live timing.** Run `G1_CAPTURE="$RUN_DIR/live-duration" ./test/run-gui-tests.sh --headless pilish-gui-test-live-duration-advances-and-settles 2>&1 | tee "$RUN_DIR/live-duration.log"`. Record `live-duration.exit`. Real one-second timers advance `Elapsed`, then a deliberately different recorded value replaces it. Fold controls and output stay unchanged between ticks. Then run `G1_CAPTURE="$RUN_DIR/long-elapsed" ./test/run-gui-tests.sh --headless pilish-gui-test-live-duration-formats-long-values 2>&1 | tee "$RUN_DIR/long-elapsed.log"` and record `long-elapsed.exit`. Real scheduled ticks show `Elapsed 4m 28s` and `Elapsed 1h 1m 1s` at standard and narrow widths.
- **Check responsive final timing.** Run `G1_CAPTURE="$RUN_DIR/duration-geometry" ./test/run-gui-tests.sh --headless pilish-gui-test-recorded-duration-responsive-footer-geometry 2>&1 | tee "$RUN_DIR/duration-geometry.log"`. Record `duration-geometry.exit`. Final durations align to each window's right edge at 104 and 54 columns, stack intact in a narrow sibling, and survive cooling.
- **Inspect the running subagent view.** Run `make test-render SELECTOR=subagent-run-view 2>&1 | tee "$RUN_DIR/run-view-unit.log"`. Record `run-view-unit.exit`. These batch tests cover the title, agent, activity, age, quiet marker, turns, context, nested runs, update limits, and a resumed call's live timer. They provide no fake-subprocess or PNG evidence.
- **Drive timing through fake Pi.** Run `G1_CAPTURE="$RUN_DIR/fake-duration" ./test/run-gui-tests.sh --headless pilish-gui-test-fake-duration-live-reload-and-resume 2>&1 | tee "$RUN_DIR/fake-duration.log"`. Record `fake-duration.exit`. The subprocess supplies `durationMs: 125000`. The display advances locally, settles on `Took 2m 5s`, and restores that value after browser resume and process reload.
- **Keep the reader's place.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-streaming-preserves-point-after-block 2>&1 | tee "$RUN_DIR/cursor.log"`. Record `cursor.exit`. Point stays on the sentinel after the block through streaming growth and final contraction.
- **Restore point after replaced preview text.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-streaming-restores-deleted-point-to-body-start 2>&1 | tee "$RUN_DIR/preview-point.log"`. Record `preview-point.exit`. Then run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-completion-restores-deleted-point-to-body-start 2>&1 | tee "$RUN_DIR/final-point.log"` and record `final-point.exit`. Both replacements leave point at the final body start.
- **Follow the selected chat through timing edits.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-selected-chat-follows-tool-duration 2>&1 | tee "$RUN_DIR/follow-duration.log"`. Record `follow-duration.exit`. With the chat selected at the tail and answer jumping disabled, the first duration row and the later reply leave both window point and the viewport at the end. This fake-backed journey provides assertion logs, not PNG evidence. Pair it with the label-asserting duration journeys so a missing label cannot satisfy the drive.
- **Keep independent views after completion.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-completion-keeps-independent-views-filled 2>&1 | tee "$RUN_DIR/completion-view.log"`. Record `completion-view.exit`. The follower stays filled through contraction and the next append, while the other reader keeps its exact start and point.
- **Keep a follower filled through disclosure.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-tool-toggle-keeps-follower-filled-with-scroll-margin 2>&1 | tee "$RUN_DIR/toggle-margin.log"` and record `toggle-margin.exit`. A real left-margin click expands two lines in the reader. The follower keeps its body-minus-two rows above the two-row margin after redisplay and the next append, while the reader keeps its start and output-section anchor. This journey provides assertion logs, not PNG evidence. Then run `./test/run-gui-tests.sh --headless pilish-gui-test-argument-toggle-keeps-follower-filled-with-scroll-margin 2>&1 | tee "$RUN_DIR/argument-margin.log"` and record `argument-margin.exit`. Real `TAB` on root and child argument controls leaves the same follower filled while the reader retains its argument-section position. Run `./test/run-gui-tests.sh --headless pilish-gui-test-argument-toggle-keeps-trailing-newline-follower 2>&1 | tee "$RUN_DIR/argument-newline.log"` and record `argument-newline.exit`. An in-flight argument header does not demote a follower sitting on the buffer's trailing newline, while readers strictly inside the rewritten region keep their mapped positions.
- **Inspect through folds and cooling.** Run `./test/run-gui-tests.sh --headless pilish-gui-test-reply-details-keyboard-help-and-safe-quit 2>&1 | tee "$RUN_DIR/details.log"`. Record `details.exit`. Real `C-h .` and `C-c C-p d` show the same literal tool report on the header, collapsed output, expanded output, and cold block. Help `q` preserves the live process, draft, and session file.
- **Close another session.** Run `G1_CAPTURE="$RUN_DIR/other-session" ./test/run-gui-tests.sh --headless pilish-gui-test-killing-session-keeps-other-chat-tool-blocks 2>&1 | tee "$RUN_DIR/other-session.log"`. Record `other-session.exit`. With `hidden` input display, three fake sessions open in turn; the first runs a read tool. Real `C-x k` in the last session's chat leaves the first chat's hot tool block unchanged. The captured fixture has one hot block and no cold block. It writes `kill-before` and `kill-after` observations and PNG frames.
- **Check the proof.** Require zero statuses and nonempty logs for all twenty commands. Require `chat-104.png`, `chat-54.png`, `chat-cooled.png`, and their matching `.el` files under `$RUN_DIR/tool-capture`. Require `bottom-54-collapsed.png` under `$RUN_DIR/bottom-controls`, `elapsed-compound-independent-edges.png` under `$RUN_DIR/live-duration`, `elapsed-minutes.png` and `elapsed-hours-narrow.png` under `$RUN_DIR/long-elapsed`, `duration-narrow-sibling.png` under `$RUN_DIR/duration-geometry`, `fake-duration-resumed.png` plus `fake-duration-reloaded.png` under `$RUN_DIR/fake-duration`, and `kill-after.png` under `$RUN_DIR/other-session`, with matching `.el` files. Use `test -s` for every file.

## Gotchas

- The large scenario and synthetic duration journeys do not execute real tools or prove a model selected them. The fake duration scenario proves the subprocess and persistence contract without executing a command.
- The point-after-block and deleted-preview tests use synthetic chat buffers. The selected-chat timing journey uses fake Pi. The tool-toggle and argument-toggle margin journeys also use synthetic two-window chats. Their expected row counts come from the live window body rather than a fixed frame size. None of these tests has PNG capture.
- PNG capture requires `x-export-frames`. Missing PNGs make a screenshot requirement blocked even when the assertions pass.
- Which buffer Emacs makes current while a session closes depends on window and buffer history. The other-session journey pins one history where another chat is next; it does not cover every layout. Its fixture proves hot-block survival only. The large cooling journey owns cold-block proof.
- Judge output within its owning block. A matching string elsewhere in the transcript is not evidence.
- Only `bash`, `subagent`, and `subagent_resume` show inline duration rows. Read, edit, write, and other tools stay quiet. Missing recorded values stay quiet rather than falling back to the local clock.
- A whole-run return receipt uses the same face and right-edge layout but is not tool output. The read-output journey owns its behavior and evidence.
- A narrow sibling can stack a shared footer in wider sibling windows too. Each duration still aligns to its own window's right edge.
- The details journey uses synthetic saved tool data inside a live fake-backed chat. Unit and fake-backed tests separately check live and recorded timing, the absence of custom metadata from native hover properties, and native-help coexistence. Headless PGTK cannot prove physical hover.
