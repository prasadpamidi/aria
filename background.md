## H3: backgrounding

Claim: Sent to the background at any point of a tool turn, the app runs no model call while away, runs no side effect twice and loses none silently, keeps a reply it had started, and answers the question on return or relaunch without the user asking again.

### today: **fails**

| Shape | Away | points backgrounded | model calls while away | model output read while away | side effects run twice | side effects lost without a word | calls reported as outcome unknown | answered without asking again | questions the user had to repeat | started replies lost | orphaned tool results | cases that hung |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Aria runs tools | comes back | 34 | 39 | 102 | 0 of 68 | 0 | 0 | 34 of 34 | 0 | 0 of 0 killed mid-reply | 0 | 0 |
| Aria runs tools | killed while away | 34 | 0 | 0 | 0 of 68 | 0 | 6 | 1 of 34 | 33 | 4 of 6 killed mid-reply | 0 | 0 |
| model runs tools | comes back | 22 | 1 | 48 | 0 of 44 | 0 | 0 | 22 of 22 | 0 | 0 of 0 killed mid-reply | 0 | 0 |
| model runs tools | killed while away | 22 | 0 | 0 | 0 of 44 | 0 | 6 | 1 of 22 | 21 | 4 of 6 killed mid-reply | 0 | 0 |

- aria-run point 1 (history.save), comes back: 5 piece(s) of model output read while away
- aria-run point 1 (history.save), comes back: 3 model call(s) while away
- model-run point 1 (history.save), comes back: 3 piece(s) of model output read while away
- model-run point 1 (history.save), comes back: 1 model call(s) while away
- aria-run point 2 (model.call), comes back: 5 piece(s) of model output read while away
- aria-run point 2 (model.call), comes back: 2 model call(s) while away
- model-run point 2 (model.call), comes back: 3 piece(s) of model output read while away
- aria-run point 3 (model.event), comes back: 5 piece(s) of model output read while away
- aria-run point 3 (model.event), comes back: 2 model call(s) while away
- model-run point 3 (model.event), comes back: 3 piece(s) of model output read while away
- aria-run point 4 (model.event), comes back: 4 piece(s) of model output read while away
- aria-run point 4 (model.event), comes back: 2 model call(s) while away
- model-run point 4 (model.event), comes back: 3 piece(s) of model output read while away
- aria-run point 5 (model.event), comes back: 4 piece(s) of model output read while away
- aria-run point 5 (model.event), comes back: 2 model call(s) while away
- model-run point 5 (ledger.pending), comes back: 3 piece(s) of model output read while away
- aria-run point 6 (model.event), comes back: 4 piece(s) of model output read while away
- aria-run point 6 (model.event), comes back: 2 model call(s) while away
- model-run point 6 (ledger.started), comes back: 3 piece(s) of model output read while away
- aria-run point 7 (ledger.pending), comes back: 4 piece(s) of model output read while away
- aria-run point 7 (ledger.pending), comes back: 2 model call(s) while away
- model-run point 7 (tool.mail__send_email.effect), comes back: 3 piece(s) of model output read while away
- aria-run point 8 (ledger.started), comes back: 4 piece(s) of model output read while away
- aria-run point 8 (ledger.started), comes back: 2 model call(s) while away
- model-run point 8 (tool.mail__send_email.return), comes back: 3 piece(s) of model output read while away
- aria-run point 9 (tool.mail__send_email.effect), comes back: 4 piece(s) of model output read while away
- aria-run point 9 (tool.mail__send_email.effect), comes back: 2 model call(s) while away
- model-run point 9 (ledger.finished), comes back: 3 piece(s) of model output read while away
- aria-run point 10 (tool.mail__send_email.return), comes back: 4 piece(s) of model output read while away
- aria-run point 10 (tool.mail__send_email.return), comes back: 2 model call(s) while away
- model-run point 10 (model.event), comes back: 3 piece(s) of model output read while away
- aria-run point 11 (ledger.finished), comes back: 4 piece(s) of model output read while away
- aria-run point 11 (ledger.finished), comes back: 2 model call(s) while away
- model-run point 11 (ledger.pending), comes back: 3 piece(s) of model output read while away
- aria-run point 12 (history.save), comes back: 4 piece(s) of model output read while away
- aria-run point 12 (history.save), comes back: 2 model call(s) while away
- model-run point 12 (ledger.started), comes back: 3 piece(s) of model output read while away
- aria-run point 13 (ledger.close), comes back: 4 piece(s) of model output read while away
- aria-run point 13 (ledger.close), comes back: 2 model call(s) while away
- model-run point 13 (tool.calendar__create_event.effect), comes back: 3 piece(s) of model output read while away

### session+suspend: **holds**

| Shape | Away | points backgrounded | model calls while away | model output read while away | side effects run twice | side effects lost without a word | calls reported as outcome unknown | answered without asking again | questions the user had to repeat | started replies lost | orphaned tool results | cases that hung |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Aria runs tools | comes back | 34 | 0 | 0 | 0 of 68 | 0 | 0 | 34 of 34 | 0 | 0 of 0 killed mid-reply | 0 | 0 |
| Aria runs tools | killed while away | 34 | 0 | 0 | 0 of 68 | 0 | 0 | 34 of 34 | 0 | 0 of 7 killed mid-reply | 0 | 0 |
| model runs tools | comes back | 22 | 0 | 0 | 0 of 44 | 0 | 0 | 22 of 22 | 0 | 0 of 0 killed mid-reply | 0 | 0 |
| model runs tools | killed while away | 22 | 0 | 0 | 0 of 44 | 0 | 0 | 22 of 22 | 0 | 0 of 7 killed mid-reply | 0 | 0 |

