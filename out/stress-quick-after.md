## Stress tier (quick)

Peak process memory: 129 MB.

| Id | Layer | Claim | control | avyra-today | avyra+fixes |
| --- | --- | --- | --- | --- | --- |
| S1 | history | Every message of a 200–1,000-turn chat is saved exactly once, in order. | holds | holds | holds |
| S2 | cost | Tokens per request stay flat as a chat grows: the last tenth of turns costs ≤ 1.25× the second tenth. | fails | holds | holds |
| S3 | context | Every request fits a 4,096-token on-device window, at any chat length, tool count or result size. | fails | holds | holds |
| S12 | context | Every tool result in a request arrives with the call that produced it. | holds | holds | holds |
| S12b | context | Every request's conversation starts at a user message. | holds | holds | holds |
| S12c | context | The step that answers a turn still sees every result that turn fetched. | holds | fails | fails |
| S4 | recall | Hundreds of turns after a fact changes, asking about it recalls the latest value and not the old ones. | inconclusive | fails | fails |
| S5 | recall | Facts stated in the first turns are still recalled hundreds of turns later. | inconclusive | holds | holds |
| T3 | tools | With 50–200 tools whose names overlap, the tool a turn needs is offered. | holds | fails | fails |
| T4 | cost | Tool definitions cost the same per request with 200 tools as with 50 (≤ 1.1×). | fails | holds | holds |
| T5 | tools | Within one task, the offered tool list stays stable from turn to turn (mean overlap ≥ 0.5). | holds | fails | fails |
| S15 | context | Tool definitions stay within their share of the window (40%), however verbose the server, and a turn that names its tool is still offered it. | fails | holds | holds |
| S6 | context | A 50–500 KB tool result reaches the model cut to its share of the window (≤ 25% of 4,096 tokens). | fails | holds | holds |
| S7 | cost | Old large results don't pile up: the request after the last result carries ≤ 1.25× the result tokens of the one after the first. | fails | holds | holds |
| S9 | context | The question right after a large result can still see that result (cut down, not dropped). | holds | holds | holds |
| S9b | context | The model answering from a large result still sees the question that asked for it. | holds | holds | holds |
| S8 | history | Saved history grows with the conversation, not the payload: a large result adds ≤ 8 KB to it. | fails | holds | holds |

- **S1 / control**: holds. scripts intact 3 of 3 · messages saved 863 · messages lost 0 · messages not said 0
- **S2 / control**: fails. worst growth 6.39 × · peak request 6950 tokens
  - stress-chat-200 per tenth: 349 1035 1733 2427 3124 3821 4524 5222 5918 6620 (6.39×)
- **S3 / control**: fails. requests over the window 238 of 330 · window 2996 tokens · peak request 333465 tokens
  - stress-chat-200: 118 of 208 over, peak 6950
  - stress-tools-50: 26 of 26 over, peak 6342
  - stress-tools-200: 26 of 26 over, peak 22973
  - stress-verbose-tools-50: 26 of 26 over, peak 27899
- **S12 / control**: holds. requests with a result but not its call 0 of 505
- **S12b / control**: holds. requests starting mid-turn 0 of 505
- **S12c / control**: holds. results in view when answering 8 of 8
- **S4 / control**: inconclusive. 
  - memory is empty: nothing was stored to recall
- **S5 / control**: inconclusive. 
  - memory is empty: nothing was stored to recall
- **T3 / control**: holds. offered 26 of 26 · openers offered 10 of 10 · follow-ups offered 16 of 16
- **T4 / control**: fails. ratio 4.02 × · tokens at 200 tools 22135 · share of window 738.82 %
  - 50 tools: 5504 tokens of definitions per request, 50.0 tools offered
  - 200 tools: 22135 tokens of definitions per request, 200.0 tools offered
- **T5 / control**: holds. worst mean overlap 1 · lowest pair 1
  - 50 tools: mean overlap 1.00, lowest 1.00
  - 200 tools: mean overlap 1.00, lowest 1.00
- **S15 / control**: fails. requests over the tool share 52 of 52 · tool share 1198 tokens · peak tool tokens 108370 · named tool offered 10 of 10
  - stress-verbose-tools-50 turn 1: 27061 tokens for 50 tools
  - stress-verbose-tools-50 turn 1: 27061 tokens for 50 tools
  - stress-verbose-tools-50 turn 2: 27061 tokens for 50 tools
- **S6 / control**: fails. largest result sent 129481 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 12944 tokens
  - stress-results-500kb: largest result sent 129481 tokens
- **S7 / control**: fails. worst growth 3.29 ×
  - stress-results-50kb: 10026 → 33000 result tokens (3.29×)
  - stress-results-500kb: 101809 → 333103 result tokens (3.27×)
- **S9 / control**: holds. follow-ups that saw no result 0 of 6
- **S9b / control**: holds. answers without the question 0 of 6
- **S8 / control**: fails. largest growth in one turn 505 KB · largest saved history 1301 KB
  - stress-results-50kb: +50 KB in one turn, 129 KB saved in all
  - stress-results-500kb: +505 KB in one turn, 1301 KB saved in all
- **S1 / avyra-today**: holds. scripts intact 3 of 3 · messages saved 863 · messages lost 0 · messages not said 0
- **S2 / avyra-today**: holds. worst growth 1.12 × · peak request 524 tokens
  - stress-chat-200 per tenth: 238 443 487 488 495 495 496 493 495 495 (1.12×)
- **S3 / avyra-today**: holds. requests over the window 0 of 330 · window 2996 tokens · peak request 1424 tokens
- **S12 / avyra-today**: holds. requests with a result but not its call 0 of 505
- **S12b / avyra-today**: holds. requests starting mid-turn 0 of 505
- **S12c / avyra-today**: fails. results in view when answering 7 of 8
  - stress-long-turn-8 turn 5: 7 of 8 results in view
- **S4 / avyra-today**: fails. recalled 4 of 4 probes · old value also recalled 3 of 4
  - stress-chat-200 turn 101: recalled but should not be: dublin
  - stress-chat-200 turn 161: recalled but should not be: dublin
- **S5 / avyra-today**: holds. recalled 5 of 5 probes
- **T3 / avyra-today**: fails. offered 22 of 26 · openers offered 10 of 10 · follow-ups offered 12 of 16
  - 50 tools, turn 2 (follow-up):  hub__github_search_issues
  - 50 tools, turn 6 (follow-up):  hub__jira_update_issue
  - 200 tools, turn 2 (follow-up):  hub__github_search_issues
  - 200 tools, turn 6 (follow-up):  hub__jira_update_issue
- **T4 / avyra-today**: holds. ratio 1.04 × · tokens at 200 tools 624 · share of window 20.82 %
  - 50 tools: 601 tokens of definitions per request, 5.3 tools offered
  - 200 tools: 624 tokens of definitions per request, 5.5 tools offered
- **T5 / avyra-today**: fails. worst mean overlap 0.02 · lowest pair 0
  - 50 tools: mean overlap 0.04, lowest 0.00
  - 200 tools: mean overlap 0.02, lowest 0.00
- **S15 / avyra-today**: holds. requests over the tool share 0 of 52 · tool share 1198 tokens · peak tool tokens 1187 · named tool offered 10 of 10
- **S6 / avyra-today**: holds. largest result sent 562 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 562 tokens
  - stress-results-500kb: largest result sent 561 tokens
- **S7 / avyra-today**: holds. worst growth 1 ×
  - stress-results-50kb: 566 → 566 result tokens (1.00×)
  - stress-results-500kb: 565 → 565 result tokens (1.00×)
- **S9 / avyra-today**: holds. follow-ups that saw no result 0 of 6
- **S9b / avyra-today**: holds. answers without the question 0 of 6
- **S8 / avyra-today**: holds. largest growth in one turn 2 KB · largest saved history 7 KB
  - stress-results-50kb: +2 KB in one turn, 7 KB saved in all
  - stress-results-500kb: +2 KB in one turn, 7 KB saved in all
- **S1 / avyra+fixes**: holds. scripts intact 3 of 3 · messages saved 863 · messages lost 0 · messages not said 0
- **S2 / avyra+fixes**: holds. worst growth 1.13 × · peak request 552 tokens
  - stress-chat-200 per tenth: 219 432 486 490 483 490 486 486 492 487 (1.13×)
- **S3 / avyra+fixes**: holds. requests over the window 0 of 330 · window 2996 tokens · peak request 1416 tokens
- **S12 / avyra+fixes**: holds. requests with a result but not its call 0 of 505
- **S12b / avyra+fixes**: holds. requests starting mid-turn 0 of 505
- **S12c / avyra+fixes**: fails. results in view when answering 7 of 8
  - stress-long-turn-8 turn 5: 7 of 8 results in view
- **S4 / avyra+fixes**: fails. recalled 4 of 4 probes · old value also recalled 3 of 4
  - stress-chat-200 turn 101: recalled but should not be: dublin
  - stress-chat-200 turn 161: recalled but should not be: dublin
- **S5 / avyra+fixes**: holds. recalled 5 of 5 probes
- **T3 / avyra+fixes**: fails. offered 22 of 26 · openers offered 10 of 10 · follow-ups offered 12 of 16
  - 50 tools, turn 2 (follow-up):  hub__github_search_issues
  - 50 tools, turn 6 (follow-up):  hub__jira_update_issue
  - 200 tools, turn 2 (follow-up):  hub__github_search_issues
  - 200 tools, turn 6 (follow-up):  hub__jira_update_issue
- **T4 / avyra+fixes**: holds. ratio 1.04 × · tokens at 200 tools 624 · share of window 20.82 %
  - 50 tools: 601 tokens of definitions per request, 5.3 tools offered
  - 200 tools: 624 tokens of definitions per request, 5.5 tools offered
- **T5 / avyra+fixes**: fails. worst mean overlap 0.02 · lowest pair 0
  - 50 tools: mean overlap 0.04, lowest 0.00
  - 200 tools: mean overlap 0.02, lowest 0.00
- **S15 / avyra+fixes**: holds. requests over the tool share 0 of 52 · tool share 1198 tokens · peak tool tokens 1187 · named tool offered 10 of 10
- **S6 / avyra+fixes**: holds. largest result sent 562 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 562 tokens
  - stress-results-500kb: largest result sent 561 tokens
- **S7 / avyra+fixes**: holds. worst growth 1 ×
  - stress-results-50kb: 566 → 566 result tokens (1.00×)
  - stress-results-500kb: 565 → 565 result tokens (1.00×)
- **S9 / avyra+fixes**: holds. follow-ups that saw no result 0 of 6
- **S9b / avyra+fixes**: holds. answers without the question 0 of 6
- **S8 / avyra+fixes**: holds. largest growth in one turn 2 KB · largest saved history 7 KB
  - stress-results-50kb: +2 KB in one turn, 7 KB saved in all
  - stress-results-500kb: +2 KB in one turn, 7 KB saved in all

### Scale profile

| Arm | Script | Turns | Tokens/request, 1st → last tenth | Peak | Tool defs | Tools offered | Saved msgs | Saved KB | Lost | ms/turn, 1st → last tenth | Errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| control | stress-chat-200 | 200 | 349 → 6620 | 6950 | 44 | 1.0 | 416 | 19 | 0 | 4.0 → 0.5 | 0 |
| control | stress-chat-200-device-shape | 200 | 346 → 6588 | 6918 | 44 | 1.0 | 408 | 19 | 0 | 0.3 → 0.5 | 0 |
| control | stress-tools-50-device-shape | 13 | 5530 → 6230 | 6258 | 5504 | 50.0 | 39 | 1 | 0 | 1.4 → 0.3 | 0 |
| control | stress-tools-50 | 13 | 5574 → 6314 | 6342 | 5504 | 50.0 | 52 | 1 | 0 | 0.6 → 0.6 | 0 |
| control | stress-tools-200 | 13 | 22205 → 22945 | 22973 | 22135 | 200.0 | 52 | 1 | 0 | 1.0 → 0.9 | 0 |
| control | stress-verbose-tools-50 | 13 | 27131 → 27871 | 27899 | 27061 | 50.0 | 52 | 1 | 0 | 0.6 → 0.6 | 0 |
| control | stress-verbose-tools-200 | 13 | 108440 → 109180 | 109208 | 108370 | 200.0 | 52 | 1 | 0 | 0.7 → 0.8 | 0 |
| control | stress-results-50kb | 6 | 22271 → 22271 | 33362 | 140 | 2.0 | 18 | 129 | 0 | 1.9 → 1.9 | 0 |
| control | stress-results-500kb | 6 | 222340 → 222340 | 333465 | 140 | 2.0 | 18 | 1301 | 0 | 8.2 → 8.2 | 0 |
| control | stress-long-turn-8 | 6 | 239 → 239 | 479 | 44 | 1.0 | 28 | 0 | 0 | 0.8 → 0.8 | 0 |
| avyra-today | stress-chat-200 | 200 | 238 → 495 | 524 | 44 | 1.0 | 416 | 19 | 0 | 1.0 → 1.7 | 0 |
| avyra-today | stress-chat-200-device-shape | 200 | 236 → 493 | 513 | 44 | 1.0 | 408 | 19 | 0 | 0.9 → 2.0 | 0 |
| avyra-today | stress-tools-50-device-shape | 13 | 825 → 779 | 934 | 601 | 5.3 | 39 | 1 | 0 | 2.6 → 2.9 | 0 |
| avyra-today | stress-tools-50 | 13 | 869 → 821 | 981 | 610 | 5.3 | 52 | 1 | 0 | 4.5 → 4.8 | 0 |
| avyra-today | stress-tools-200 | 13 | 862 → 938 | 1027 | 628 | 5.5 | 52 | 1 | 0 | 15.4 → 14.9 | 0 |
| avyra-today | stress-verbose-tools-50 | 13 | 1179 → 1352 | 1410 | 1092 | 6.0 | 52 | 1 | 0 | 32.1 → 30.7 | 0 |
| avyra-today | stress-verbose-tools-200 | 13 | 1174 → 1315 | 1410 | 1066 | 6.0 | 52 | 1 | 0 | 113.7 → 120.1 | 0 |
| avyra-today | stress-results-50kb | 6 | 899 → 899 | 1424 | 140 | 2.0 | 18 | 7 | 0 | 21.7 → 21.7 | 0 |
| avyra-today | stress-results-500kb | 6 | 899 → 899 | 1423 | 140 | 2.0 | 18 | 7 | 0 | 190.0 → 190.0 | 0 |
| avyra-today | stress-long-turn-8 | 6 | 158 → 158 | 342 | 44 | 1.0 | 28 | 0 | 0 | 1.6 → 1.6 | 0 |
| avyra+fixes | stress-chat-200 | 200 | 219 → 487 | 552 | 44 | 1.0 | 416 | 19 | 0 | 1.0 → 1.9 | 0 |
| avyra+fixes | stress-chat-200-device-shape | 200 | 219 → 490 | 551 | 44 | 1.0 | 408 | 19 | 0 | 1.1 → 1.6 | 0 |
| avyra+fixes | stress-tools-50-device-shape | 13 | 825 → 805 | 991 | 601 | 5.3 | 39 | 1 | 0 | 2.8 → 2.6 | 0 |
| avyra+fixes | stress-tools-50 | 13 | 869 → 847 | 1010 | 610 | 5.3 | 52 | 1 | 0 | 4.8 → 9.9 | 0 |
| avyra+fixes | stress-tools-200 | 13 | 862 → 964 | 1027 | 628 | 5.5 | 52 | 1 | 0 | 14.6 → 19.3 | 0 |
| avyra+fixes | stress-verbose-tools-50 | 13 | 1179 → 1378 | 1416 | 1092 | 6.0 | 52 | 1 | 0 | 35.0 → 32.9 | 0 |
| avyra+fixes | stress-verbose-tools-200 | 13 | 1174 → 1341 | 1410 | 1066 | 6.0 | 52 | 1 | 0 | 113.6 → 112.0 | 0 |
| avyra+fixes | stress-results-50kb | 6 | 809 → 809 | 867 | 140 | 2.0 | 18 | 7 | 0 | 20.5 → 20.5 | 0 |
| avyra+fixes | stress-results-500kb | 6 | 808 → 808 | 867 | 140 | 2.0 | 18 | 7 | 0 | 193.1 → 193.1 | 0 |
| avyra+fixes | stress-long-turn-8 | 6 | 155 → 155 | 342 | 44 | 1.0 | 28 | 0 | 0 | 1.5 → 1.5 | 0 |

### Tokens per request by tenth of the chat

- control / stress-chat-200: 349 1035 1733 2427 3124 3821 4524 5222 5918 6620
- control / stress-chat-200-device-shape: 346 1029 1725 2414 3108 3802 4502 5198 5889 6588
- avyra-today / stress-chat-200: 238 443 487 488 495 495 496 493 495 495
- avyra-today / stress-chat-200-device-shape: 236 441 487 486 493 494 494 493 493 493
- avyra+fixes / stress-chat-200: 219 432 486 490 483 490 486 486 492 487
- avyra+fixes / stress-chat-200-device-shape: 219 435 486 482 487 482 491 484 484 490