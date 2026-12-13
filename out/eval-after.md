| Id | Layer | Claim | control | avyra-today | avyra+fixes |
| --- | --- | --- | --- | --- | --- |
| R1 | history | Every message of a long chat is saved exactly once, in order. | holds | holds | holds |
| R1b | history | Injected context (recalled memories, summaries) is never saved as conversation. | inconclusive | holds | holds |
| R1d | history | A turn that ends in an error still saves what the user said and every step that finished. | fails | fails | fails |
| R2 | loop | A call to a tool that doesn't exist is reported to the model, not fatal to the turn. | holds | holds | holds |
| R2b | loop | A model that keeps calling a made-up tool still answers the turn. | fails | fails | fails |
| F1 | memory | Automatic fact extraction runs once per user turn. | fails | holds | holds |
| F1b | memory | Facts the user states are proposed for memory on that turn. | fails | holds | holds |
| F1c | memory | Each proposed fact carries the words of the turn that stated it, even after the window trims them. | fails | holds | holds |
| F2 | memory | When a fact changes (a move), the new value replaces the old one. | inconclusive | fails | fails |
| F3 | recall | Turns unrelated to the user recall no personal memories. | inconclusive | fails | holds |
| F3b | recall | Turns about the user recall the relevant, current fact. | inconclusive | fails | fails |
| T1 | tools | A follow-up turn that doesn't name its tool is still offered it. | holds | fails | fails |
| T2 | cost | Tokens spent on tools per request stay flat as the chat grows (last 3 turns ≤ 1.25× turns 2–4). | fails | holds | holds |
| A1 | context | Every request the assembler builds fits its context budget. | inconclusive | holds | holds |
| M5 | cost | A turn makes at most one hidden model call (summary, extraction, validation). | holds | fails | fails |
| R6 | cost | History summaries are extended and reused, not recomputed on most turns. | inconclusive | fails | holds |
| R6b | history | Every earlier user message reaches the model, in a summary or verbatim. | holds | holds | holds |

- **R1 / control**: holds. scripts intact 3 of 3 · messages lost 0 · messages not said 0
- **R1b / control**: inconclusive. 
  - nothing was recalled or summarized, so nothing was injected
- **R1d / control**: fails. messages lost 1 · messages not said 0
  - lost user: I want to visit Lisbon in May
- **R2 / control**: holds. turns ended by an error 0 · model told the real tool names 1
  - result: No tool named "weather_lookup". The call did nothing. The tools you can call are: simplemcp__get_wea
- **R2b / control**: fails. turns left without an answer 1 of 1 · most steps in a turn 10
  - turn 1: 10 made-up calls, no answer
- **F1 / control**: fails. extractor calls 0 for 12 turns
- **F1b / control**: fails. expectations met 0 of 5 · rate 0 %
  - turn 2: fact not proposed: vegetarian
  - turn 3: fact not proposed: dublin
  - turn 6: fact not proposed: austin
  - turn 2: fact not proposed: vegetarian
- **F1c / control**: fails. 
  - no fact was proposed, so no provenance could be checked
- **F2 / control**: inconclusive. 
  - memory is empty: nothing was stored to update
- **F3 / control**: inconclusive. 
  - memory is empty: recall had nothing to return
- **F3b / control**: inconclusive. 
  - memory is empty: recall had nothing to return
- **T1 / control**: holds. expectations met 4 of 4 · rate 100 %
- **T2 / control**: fails. tool tokens, turns 2–4 3309 · tool tokens, last 3 6951 · growth 2.10 × · peak share of request 98.48 %
  - per turn: 2095 2702 3309 3916 4523 5130 5737 6344 6951 7558
- **A1 / control**: inconclusive. 
  - no context assembler in this arm
- **M5 / control**: holds. max per turn 0 · mean per turn 0
- **R6 / control**: inconclusive. 
  - no summarization in this arm
- **R6b / control**: holds. earlier messages missing 0 of 190
- **R1 / avyra-today**: holds. scripts intact 3 of 3 · messages lost 0 · messages not said 0
- **R1b / avyra-today**: holds. injected messages saved 0 · turns that recalled 18 · summaries made 28
- **R1d / avyra-today**: fails. messages lost 1 · messages not said 0
  - lost user: I want to visit Lisbon in May
- **R2 / avyra-today**: holds. turns ended by an error 0 · model told the real tool names 1
  - result: No tool named "weather_lookup". The call did nothing. The tools you can call are: simplemcp__get_wea
- **R2b / avyra-today**: fails. turns left without an answer 1 of 1 · most steps in a turn 10
  - turn 1: 10 made-up calls, no answer
- **F1 / avyra-today**: holds. extractor calls 12 for 12 turns
- **F1b / avyra-today**: holds. expectations met 5 of 5 · rate 100 %
- **F1c / avyra-today**: holds. proposals with the turn's words 2 of 2
- **F2 / avyra-today**: fails. stored facts 3
  - new value stored: true
  - old value still stored: true
  - user is vegetarian
  - user lives in austin
- **F3 / avyra-today**: fails. expectations met 0 of 6 · rate 0 %
  - turn 5: recalled but should not be: vegetarian
  - turn 5: recalled but should not be: dublin
  - turn 7: recalled but should not be: dublin
  - turn 8: recalled but should not be: vegetarian
- **F3b / avyra-today**: fails. expectations met 2 of 3 · rate 66.67 %
  - turn 7: recalled but should not be: dublin
- **T1 / avyra-today**: fails. expectations met 1 of 4 · rate 25 %
  - turn 2: tool not offered: simplemcp__get_forecast
  - turn 3: tool not offered: simplemcp__get_weather
  - turn 5: tool not offered: simplemcp__get_forecast
- **T2 / avyra-today**: holds. tool tokens, turns 2–4 1255 · tool tokens, last 3 1255 · growth 1 × · peak share of request 94.78 %
  - per turn: 690 1255 1255 1255 1255 1255 1255 1255 1255 1255
- **A1 / avyra-today**: holds. requests over budget 0 of 42 · tool results truncated 0 · messages dropped 0
- **M5 / avyra-today**: fails. max per turn 3 · mean per turn 1.82
  - extract: 28
  - normalize: 3
  - summarize: 20
- **R6 / avyra-today**: fails. turns that re-summarized 16 of 16 · rate 100 % · turns sent without a summary 0
- **R6b / avyra-today**: holds. earlier messages missing 0 of 190
- **R1 / avyra+fixes**: holds. scripts intact 3 of 3 · messages lost 0 · messages not said 0
- **R1b / avyra+fixes**: holds. injected messages saved 0 · turns that recalled 11 · summaries made 11
- **R1d / avyra+fixes**: fails. messages lost 1 · messages not said 0
  - lost user: I want to visit Lisbon in May
- **R2 / avyra+fixes**: holds. turns ended by an error 0 · model told the real tool names 1
  - result: No tool named "weather_lookup". The call did nothing. The tools you can call are: simplemcp__get_wea
- **R2b / avyra+fixes**: fails. turns left without an answer 1 of 1 · most steps in a turn 10
  - turn 1: 10 made-up calls, no answer
- **F1 / avyra+fixes**: holds. extractor calls 12 for 12 turns
- **F1b / avyra+fixes**: holds. expectations met 5 of 5 · rate 100 %
- **F1c / avyra+fixes**: holds. proposals with the turn's words 2 of 2
- **F2 / avyra+fixes**: fails. stored facts 3
  - new value stored: true
  - old value still stored: true
  - user is vegetarian
  - user lives in austin
- **F3 / avyra+fixes**: holds. expectations met 6 of 6 · rate 100 %
- **F3b / avyra+fixes**: fails. expectations met 2 of 3 · rate 66.67 %
  - turn 7: not recalled: austin
- **T1 / avyra+fixes**: fails. expectations met 1 of 4 · rate 25 %
  - turn 2: tool not offered: simplemcp__get_forecast
  - turn 3: tool not offered: simplemcp__get_weather
  - turn 5: tool not offered: simplemcp__get_forecast
- **T2 / avyra+fixes**: holds. tool tokens, turns 2–4 1443 · tool tokens, last 3 1632 · growth 1.13 × · peak share of request 94.78 %
  - per turn: 690 1255 1255 1820 1255 1820 1255 1820 1255 1820
- **A1 / avyra+fixes**: holds. requests over budget 0 of 42 · tool results truncated 0 · messages dropped 0
- **M5 / avyra+fixes**: fails. max per turn 2 · mean per turn 1.39
  - extract: 28
  - normalize: 3
  - summarize: 8
- **R6 / avyra+fixes**: holds. turns that re-summarized 6 of 16 · rate 37.50 % · turns sent without a summary 0
- **R6b / avyra+fixes**: holds. earlier messages missing 0 of 190