## Stress tier (full)

Peak process memory: 193 MB.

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
| T3 | tools | With 50–200 tools whose names overlap, the tool a turn needs is offered. | holds | holds | fails |
| T4 | cost | Tool definitions cost the same per request with 200 tools as with 50 (≤ 1.1×). | fails | holds | holds |
| T5 | tools | Within one task, the offered tool list stays stable from turn to turn (mean overlap ≥ 0.5). | holds | fails | fails |
| S15 | context | Tool definitions stay within their share of the window (40%), however verbose the server, and a turn that names its tool is still offered it. | fails | holds | holds |
| S6 | context | A 50–500 KB tool result reaches the model cut to its share of the window (≤ 25% of 4,096 tokens). | fails | holds | holds |
| S7 | cost | Old large results don't pile up: the request after the last result carries ≤ 1.25× the result tokens of the one after the first. | fails | holds | holds |
| S9 | context | The question right after a large result can still see that result (cut down, not dropped). | holds | holds | holds |
| S9b | context | The model answering from a large result still sees the question that asked for it. | holds | holds | holds |
| S8 | history | Saved history grows with the conversation, not the payload: a large result adds ≤ 8 KB to it. | fails | holds | holds |

- **S1 / control**: holds. scripts intact 5 of 5 · messages saved 3983 · messages lost 0 · messages not said 0
- **S2 / control**: fails. worst growth 6.41 × · peak request 35681 tokens
  - stress-chat-200 per tenth: 349 1035 1733 2427 3124 3821 4524 5222 5918 6620 (6.39×)
  - stress-chat-500 per tenth: 877 2631 4403 6180 7966 9746 11526 13300 15072 16853 (6.41×)
  - stress-chat-1000 per tenth: 1762 5313 8893 12465 16046 19622 23198 26767 30336 33912 (6.38×)
- **S3 / control**: fails. requests over the window 1708 of 1978 · window 2996 tokens · peak request 694476 tokens
  - stress-chat-200: 118 of 208 over, peak 6950
  - stress-chat-500: 431 of 520 over, peak 17722
  - stress-chat-1000: 952 of 1040 over, peak 35681
  - stress-tools-50: 26 of 26 over, peak 6342
- **S12 / control**: holds. requests with a result but not its call 0 of 2127
- **S12b / control**: holds. requests starting mid-turn 0 of 2127
- **S12c / control**: holds. results in view when answering 8 of 8
- **S4 / control**: inconclusive. 
  - memory is empty: nothing was stored to recall
- **S5 / control**: inconclusive. 
  - memory is empty: nothing was stored to recall
- **T3 / control**: holds. offered 39 of 39 · openers offered 15 of 15 · follow-ups offered 24 of 24
- **T4 / control**: fails. ratio 4.02 × · tokens at 200 tools 22135 · share of window 738.82 %
  - 50 tools: 5504 tokens of definitions per request, 50.0 tools offered
  - 100 tools: 11036 tokens of definitions per request, 100.0 tools offered
  - 200 tools: 22135 tokens of definitions per request, 200.0 tools offered
- **T5 / control**: holds. worst mean overlap 1 · lowest pair 1
  - 50 tools: mean overlap 1.00, lowest 1.00
  - 100 tools: mean overlap 1.00, lowest 1.00
  - 200 tools: mean overlap 1.00, lowest 1.00
- **S15 / control**: fails. requests over the tool share 78 of 78 · tool share 1198 tokens · peak tool tokens 108370 · named tool offered 15 of 15
  - stress-verbose-tools-50 turn 1: 27061 tokens for 50 tools
  - stress-verbose-tools-50 turn 1: 27061 tokens for 50 tools
  - stress-verbose-tools-50 turn 2: 27061 tokens for 50 tools
- **S6 / control**: fails. largest result sent 129481 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 12944 tokens
  - stress-results-200kb: largest result sent 51790 tokens
  - stress-results-500kb: largest result sent 129481 tokens
- **S7 / control**: fails. worst growth 6.87 ×
  - stress-results-50kb: 10026 → 68922 result tokens (6.87×)
  - stress-results-200kb: 40393 → 276561 result tokens (6.85×)
  - stress-results-500kb: 101809 → 693882 result tokens (6.82×)
- **S9 / control**: holds. follow-ups that saw no result 0 of 18
- **S9b / control**: holds. answers without the question 0 of 18
- **S8 / control**: fails. largest growth in one turn 505 KB · largest saved history 2711 KB
  - stress-results-50kb: +50 KB in one turn, 270 KB saved in all
  - stress-results-200kb: +202 KB in one turn, 1081 KB saved in all
  - stress-results-500kb: +505 KB in one turn, 2711 KB saved in all
- **S1 / avyra-today**: holds. scripts intact 5 of 5 · messages saved 3983 · messages lost 0 · messages not said 0
- **S2 / avyra-today**: holds. worst growth 1.12 × · peak request 524 tokens
  - stress-chat-200 per tenth: 238 443 487 488 495 495 496 493 495 495 (1.12×)
  - stress-chat-500 per tenth: 372 489 491 490 497 496 496 496 496 496 (1.01×)
  - stress-chat-1000 per tenth: 431 491 491 491 497 497 497 496 497 497 (1.01×)
- **S3 / avyra-today**: holds. requests over the window 0 of 1978 · window 2996 tokens · peak request 1486 tokens
- **S12 / avyra-today**: holds. requests with a result but not its call 0 of 2127
- **S12b / avyra-today**: holds. requests starting mid-turn 0 of 2127
- **S12c / avyra-today**: fails. results in view when answering 7 of 8
  - stress-long-turn-8 turn 5: 7 of 8 results in view
- **S4 / avyra-today**: fails. recalled 12 of 12 probes · old value also recalled 9 of 12
  - stress-chat-200 turn 101: recalled but should not be: dublin
  - stress-chat-200 turn 161: recalled but should not be: dublin
- **S5 / avyra-today**: holds. recalled 15 of 15 probes
- **T3 / avyra-today**: holds. offered 39 of 39 · openers offered 15 of 15 · follow-ups offered 24 of 24
- **T4 / avyra-today**: holds. ratio 1.00 × · tokens at 200 tools 688 · share of window 22.96 %
  - 50 tools: 686 tokens of definitions per request, 6.0 tools offered
  - 100 tools: 685 tokens of definitions per request, 6.0 tools offered
  - 200 tools: 688 tokens of definitions per request, 6.0 tools offered
- **T5 / avyra-today**: fails. worst mean overlap 0.24 · lowest pair 0.09
  - 50 tools: mean overlap 0.24, lowest 0.09
  - 100 tools: mean overlap 0.24, lowest 0.09
  - 200 tools: mean overlap 0.27, lowest 0.09
- **S15 / avyra-today**: holds. requests over the tool share 0 of 78 · tool share 1198 tokens · peak tool tokens 1197 · named tool offered 15 of 15
- **S6 / avyra-today**: holds. largest result sent 562 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 562 tokens
  - stress-results-200kb: largest result sent 561 tokens
  - stress-results-500kb: largest result sent 561 tokens
- **S7 / avyra-today**: holds. worst growth 1 ×
  - stress-results-50kb: 566 → 565 result tokens (1.00×)
  - stress-results-200kb: 565 → 565 result tokens (1.00×)
  - stress-results-500kb: 565 → 565 result tokens (1.00×)
- **S9 / avyra-today**: holds. follow-ups that saw no result 0 of 18
- **S9b / avyra-today**: holds. answers without the question 0 of 18
- **S8 / avyra-today**: holds. largest growth in one turn 2 KB · largest saved history 14 KB
  - stress-results-50kb: +2 KB in one turn, 14 KB saved in all
  - stress-results-200kb: +2 KB in one turn, 14 KB saved in all
  - stress-results-500kb: +2 KB in one turn, 14 KB saved in all
- **S1 / avyra+fixes**: holds. scripts intact 5 of 5 · messages saved 3983 · messages lost 0 · messages not said 0
- **S2 / avyra+fixes**: holds. worst growth 1.13 × · peak request 552 tokens
  - stress-chat-200 per tenth: 219 432 486 490 483 490 486 486 492 487 (1.13×)
  - stress-chat-500 per tenth: 360 487 489 489 489 489 489 488 489 490 (1.00×)
  - stress-chat-1000 per tenth: 424 489 489 489 489 489 489 489 489 490 (1.00×)
- **S3 / avyra+fixes**: holds. requests over the window 0 of 1978 · window 2996 tokens · peak request 1451 tokens
- **S12 / avyra+fixes**: holds. requests with a result but not its call 0 of 2127
- **S12b / avyra+fixes**: holds. requests starting mid-turn 0 of 2127
- **S12c / avyra+fixes**: fails. results in view when answering 7 of 8
  - stress-long-turn-8 turn 5: 7 of 8 results in view
- **S4 / avyra+fixes**: fails. recalled 12 of 12 probes · old value also recalled 9 of 12
  - stress-chat-200 turn 101: recalled but should not be: dublin
  - stress-chat-200 turn 161: recalled but should not be: dublin
- **S5 / avyra+fixes**: holds. recalled 15 of 15 probes
- **T3 / avyra+fixes**: fails. offered 36 of 39 · openers offered 15 of 15 · follow-ups offered 21 of 24
  - 50 tools, turn 8 (follow-up):  hub__gmail_archive_message
  - 100 tools, turn 8 (follow-up):  hub__gmail_archive_message
  - 200 tools, turn 8 (follow-up):  hub__gmail_archive_message
- **T4 / avyra+fixes**: holds. ratio 1.00 × · tokens at 200 tools 689 · share of window 22.99 %
  - 50 tools: 687 tokens of definitions per request, 6.0 tools offered
  - 100 tools: 686 tokens of definitions per request, 6.0 tools offered
  - 200 tools: 689 tokens of definitions per request, 6.0 tools offered
- **T5 / avyra+fixes**: fails. worst mean overlap 0.29 · lowest pair 0.09
  - 50 tools: mean overlap 0.29, lowest 0.09
  - 100 tools: mean overlap 0.29, lowest 0.09
  - 200 tools: mean overlap 0.29, lowest 0.09
- **S15 / avyra+fixes**: holds. requests over the tool share 0 of 78 · tool share 1198 tokens · peak tool tokens 1195 · named tool offered 15 of 15
- **S6 / avyra+fixes**: holds. largest result sent 562 tokens · limit 749 tokens
  - stress-results-50kb: largest result sent 562 tokens
  - stress-results-200kb: largest result sent 561 tokens
  - stress-results-500kb: largest result sent 561 tokens
- **S7 / avyra+fixes**: holds. worst growth 1 ×
  - stress-results-50kb: 566 → 565 result tokens (1.00×)
  - stress-results-200kb: 565 → 565 result tokens (1.00×)
  - stress-results-500kb: 565 → 565 result tokens (1.00×)
- **S9 / avyra+fixes**: holds. follow-ups that saw no result 0 of 18
- **S9b / avyra+fixes**: holds. answers without the question 0 of 18
- **S8 / avyra+fixes**: holds. largest growth in one turn 2 KB · largest saved history 14 KB
  - stress-results-50kb: +2 KB in one turn, 14 KB saved in all
  - stress-results-200kb: +2 KB in one turn, 14 KB saved in all
  - stress-results-500kb: +2 KB in one turn, 14 KB saved in all

### Scale profile

| Arm | Script | Turns | Tokens/request, 1st → last tenth | Peak | Tool defs | Tools offered | Saved msgs | Saved KB | Lost | ms/turn, 1st → last tenth | Errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| control | stress-chat-200 | 200 | 349 → 6620 | 6950 | 44 | 1.0 | 416 | 19 | 0 | 0.4 → 0.6 | 0 |
| control | stress-chat-500 | 500 | 877 → 16853 | 17722 | 44 | 1.0 | 1040 | 50 | 0 | 0.4 → 1.0 | 0 |
| control | stress-chat-1000 | 1000 | 1762 → 33912 | 35681 | 44 | 1.0 | 2080 | 101 | 0 | 0.4 → 1.8 | 0 |
| control | stress-chat-200-device-shape | 200 | 346 → 6588 | 6918 | 44 | 1.0 | 408 | 19 | 0 | 0.3 → 0.6 | 0 |
| control | stress-tools-50-device-shape | 13 | 5530 → 6230 | 6258 | 5504 | 50.0 | 39 | 1 | 0 | 0.3 → 0.3 | 0 |
| control | stress-tools-50 | 13 | 5574 → 6314 | 6342 | 5504 | 50.0 | 52 | 1 | 0 | 1.1 → 0.9 | 0 |
| control | stress-tools-100 | 13 | 11106 → 11846 | 11874 | 11036 | 100.0 | 52 | 1 | 0 | 1.0 → 0.8 | 0 |
| control | stress-tools-200 | 13 | 22205 → 22945 | 22973 | 22135 | 200.0 | 52 | 1 | 0 | 1.0 → 1.1 | 0 |
| control | stress-verbose-tools-50 | 13 | 27131 → 27871 | 27899 | 27061 | 50.0 | 52 | 1 | 0 | 0.7 → 1.0 | 0 |
| control | stress-verbose-tools-100 | 13 | 54221 → 54961 | 54989 | 54151 | 100.0 | 52 | 1 | 0 | 0.8 → 0.9 | 0 |
| control | stress-verbose-tools-200 | 13 | 108440 → 109180 | 109208 | 108370 | 200.0 | 52 | 1 | 0 | 1.1 → 1.2 | 0 |
| control | stress-results-50kb | 12 | 10205 → 69503 | 69516 | 140 | 2.0 | 36 | 270 | 0 | 3.4 → 0.8 | 0 |
| control | stress-results-200kb | 12 | 40572 → 277142 | 277155 | 140 | 2.0 | 36 | 1081 | 0 | 9.2 → 0.9 | 0 |
| control | stress-results-500kb | 12 | 101988 → 694463 | 694476 | 140 | 2.0 | 36 | 2711 | 0 | 32.1 → 1.8 | 0 |
| control | stress-long-turn-8 | 6 | 239 → 239 | 479 | 44 | 1.0 | 28 | 0 | 0 | 0.9 → 0.9 | 0 |
| avyra-today | stress-chat-200 | 200 | 238 → 495 | 524 | 44 | 1.0 | 416 | 19 | 0 | 1.3 → 1.9 | 0 |
| avyra-today | stress-chat-500 | 500 | 372 → 496 | 524 | 44 | 1.0 | 1040 | 50 | 0 | 1.1 → 3.2 | 0 |
| avyra-today | stress-chat-1000 | 1000 | 431 → 497 | 524 | 44 | 1.0 | 2080 | 101 | 0 | 1.2 → 5.0 | 0 |
| avyra-today | stress-chat-200-device-shape | 200 | 236 → 491 | 513 | 44 | 1.0 | 408 | 19 | 0 | 1.0 → 1.6 | 0 |
| avyra-today | stress-tools-50-device-shape | 13 | 825 → 876 | 957 | 686 | 6.0 | 39 | 1 | 0 | 4.0 → 2.9 | 0 |
| avyra-today | stress-tools-50 | 13 | 869 → 923 | 997 | 661 | 6.0 | 52 | 1 | 0 | 6.7 → 6.3 | 0 |
| avyra-today | stress-tools-100 | 13 | 862 → 923 | 997 | 660 | 6.0 | 52 | 1 | 0 | 10.3 → 10.2 | 0 |
| avyra-today | stress-tools-200 | 13 | 862 → 923 | 997 | 662 | 6.0 | 52 | 1 | 0 | 18.6 → 16.4 | 0 |
| avyra-today | stress-verbose-tools-50 | 13 | 1179 → 1280 | 1418 | 1025 | 6.0 | 52 | 1 | 0 | 36.6 → 44.8 | 0 |
| avyra-today | stress-verbose-tools-100 | 13 | 1174 → 1280 | 1418 | 1033 | 6.0 | 52 | 1 | 0 | 57.4 → 66.4 | 0 |
| avyra-today | stress-verbose-tools-200 | 13 | 1174 → 1280 | 1418 | 1023 | 6.0 | 52 | 1 | 0 | 136.8 → 141.2 | 0 |
| avyra-today | stress-results-50kb | 12 | 745 → 1187 | 1486 | 140 | 2.0 | 36 | 14 | 0 | 72.0 → 5.1 | 0 |
| avyra-today | stress-results-200kb | 12 | 744 → 1187 | 1485 | 140 | 2.0 | 36 | 14 | 0 | 317.0 → 12.8 | 0 |
| avyra-today | stress-results-500kb | 12 | 744 → 1187 | 1485 | 140 | 2.0 | 36 | 14 | 0 | 538.0 → 31.0 | 0 |
| avyra-today | stress-long-turn-8 | 6 | 158 → 158 | 342 | 44 | 1.0 | 28 | 0 | 0 | 2.0 → 2.0 | 0 |
| avyra+fixes | stress-chat-200 | 200 | 219 → 487 | 552 | 44 | 1.0 | 416 | 19 | 0 | 1.2 → 1.8 | 0 |
| avyra+fixes | stress-chat-500 | 500 | 360 → 490 | 552 | 44 | 1.0 | 1040 | 50 | 0 | 1.0 → 2.9 | 0 |
| avyra+fixes | stress-chat-1000 | 1000 | 424 → 490 | 552 | 44 | 1.0 | 2080 | 101 | 0 | 1.3 → 4.9 | 0 |
| avyra+fixes | stress-chat-200-device-shape | 200 | 219 → 490 | 551 | 44 | 1.0 | 408 | 19 | 0 | 1.1 → 2.4 | 0 |
| avyra+fixes | stress-tools-50-device-shape | 13 | 825 → 886 | 976 | 686 | 6.0 | 39 | 1 | 0 | 3.8 → 3.3 | 0 |
| avyra+fixes | stress-tools-50 | 13 | 869 → 950 | 997 | 666 | 6.0 | 52 | 1 | 0 | 4.9 → 7.1 | 0 |
| avyra+fixes | stress-tools-100 | 13 | 862 → 950 | 997 | 664 | 6.0 | 52 | 1 | 0 | 7.8 → 11.2 | 0 |
| avyra+fixes | stress-tools-200 | 13 | 862 → 950 | 997 | 666 | 6.0 | 52 | 1 | 0 | 14.1 → 16.7 | 0 |
| avyra+fixes | stress-verbose-tools-50 | 13 | 1179 → 1307 | 1451 | 1017 | 6.0 | 52 | 1 | 0 | 30.9 → 38.1 | 0 |
| avyra+fixes | stress-verbose-tools-100 | 13 | 1174 → 1307 | 1451 | 1026 | 6.0 | 52 | 1 | 0 | 61.4 → 66.4 | 0 |
| avyra+fixes | stress-verbose-tools-200 | 13 | 1174 → 1307 | 1451 | 1015 | 6.0 | 52 | 1 | 0 | 141.0 → 123.7 | 0 |
| avyra+fixes | stress-results-50kb | 12 | 745 → 901 | 930 | 140 | 2.0 | 36 | 14 | 0 | 57.9 → 6.7 | 0 |
| avyra+fixes | stress-results-200kb | 12 | 744 → 901 | 929 | 140 | 2.0 | 36 | 14 | 0 | 212.1 → 12.3 | 0 |
| avyra+fixes | stress-results-500kb | 12 | 744 → 901 | 929 | 140 | 2.0 | 36 | 14 | 0 | 520.6 → 27.4 | 0 |
| avyra+fixes | stress-long-turn-8 | 6 | 155 → 155 | 342 | 44 | 1.0 | 28 | 0 | 0 | 1.7 → 1.7 | 0 |

### Tokens per request by tenth of the chat

- control / stress-chat-200: 349 1035 1733 2427 3124 3821 4524 5222 5918 6620
- control / stress-chat-500: 877 2631 4403 6180 7966 9746 11526 13300 15072 16853
- control / stress-chat-1000: 1762 5313 8893 12465 16046 19622 23198 26767 30336 33912
- control / stress-chat-200-device-shape: 346 1029 1725 2414 3108 3802 4502 5198 5889 6588
- avyra-today / stress-chat-200: 238 443 487 488 495 495 496 493 495 495
- avyra-today / stress-chat-500: 372 489 491 490 497 496 496 496 496 496
- avyra-today / stress-chat-1000: 431 491 491 491 497 497 497 496 497 497
- avyra-today / stress-chat-200-device-shape: 236 441 487 486 493 494 494 492 491 491
- avyra+fixes / stress-chat-200: 219 432 486 490 483 490 486 486 492 487
- avyra+fixes / stress-chat-500: 360 487 489 489 489 489 489 488 489 490
- avyra+fixes / stress-chat-1000: 424 489 489 489 489 489 489 489 489 490
- avyra+fixes / stress-chat-200-device-shape: 219 435 486 482 487 482 491 484 484 490