# F4 Claude spike: raw summary

```
date:        2026-10-08T23:00:58Z
claude:      2.1.293 (Claude Code)
kernel:      Linux 6.18.15-hydrangeaos26.07
cpus:        9
memory:      32064 MiB
model:       claude-haiku-5-5
base url:    http://127.0.0.1:9098
auth:        placeholder token (proxy injects)
```

## Runs

| run | phase | rc | terminal/stop reason | tool calls issued | b.txt | result text | stderr |
|---|---|---|---|---|---|---|---|
| h-parallel | halt | 0 | tool_deferred | Read>Read | no | - | - |
| h-postblock-exit2 | halt | 0 | completed | Read | no | I stopped after step 1. A PostToolUse ho | - |
| h-postblock-json | halt | 0 | completed | Read | no | The post-tool hook stopped the run after | - |
| h-postcontinue-false | halt | 0 | hook_stopped | Read | no | - | - |
| h-posthold-flushed | halt | -9 | - | Read | no | - | - |
| h-postkill | halt | -9 | - | Read | no | - | - |
| h-postkill-flushed | halt | -9 | - | Read | no | - | - |
| h-poststop | halt | -9 | - | Read | no | - | - |
| h-poststop-flushed | halt | -9 | - | Read | no | - | - |
| h-predefer2 | halt | 0 | tool_deferred | Read>Write | no | - | - |
| h-prekill2 | halt | -9 | - | Read>Write | no | - | - |
| h-sj-closed | halt | 0 | tool_deferred | Read>Write | no | - | - |
| h-sj-open | halt | -9 | tool_deferred | Read>Write | no | - | - |
| lat-cold-01 | cold | 0 | completed | - | no | ok | - |
| lat-cold-02 | cold | 0 | completed | - | no | ok | - |
| lat-cold-03 | cold | 0 | completed | - | no | ok | - |
| lat-cold-04 | cold | 0 | completed | - | no | ok | - |
| lat-cold-05 | cold | 0 | completed | - | no | ok | - |
| lat-cold-06 | cold | 0 | completed | - | no | ok | - |
| lat-cold-07 | cold | 0 | completed | - | no | ok | - |
| lat-cold-08 | cold | 0 | completed | - | no | ok | - |
| lat-cold-09 | cold | 0 | completed | - | no | ok | - |
| lat-cold-10 | cold | 0 | completed | - | no | ok | - |
| lat-fresh-01 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-02 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-03 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-04 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-05 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-06 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-07 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-08 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-09 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-fresh-10 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-01 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-02 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-03 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-04 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-05 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-06 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-07 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-08 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-09 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| lat-resume-10 | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| preflight | cold | 0 | completed | - | no | ok | - |
| q-h-postblock-exit2-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-postblock-json-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-posthold-flushed-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-postkill-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-postkill-flushed-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-poststop-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-poststop-flushed-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-prekill2-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-h-resumed-done-empty | resume | 1 | - | - | yes | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-p-dropmarker-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-p-dropresult-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| q-p-droptooluse-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| qn-h-postblock-json | resume | 0 | completed | Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-h-posthold-flushed | resume | 0 | completed | Read>Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-h-postkill | resume | 0 | completed | Read>Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-h-prekill2 | resume | 0 | completed | Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-p-dropmarker | resume | 0 | completed | Read>Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-p-dropresult | resume | 0 | completed | Read>Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| qn-p-droptooluse | resume | 0 | completed | Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-continue | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-diffnew-full | resume | 0 | completed | Read | no | DONE HYDRANGEA RESUME SPIKE ALPHA  The w | - |
| r-D2-diffnew-jsonl | resume | 0 | completed | Read | no | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-diffnew-rewrite | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-diffold-continue | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| r-D2-diffold-full | resume | 0 | completed | Read | no | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-empty | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-noprompt | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-same-jsonl | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-D2-stdin-sj | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-S1-continue | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| r-S1-empty | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| r-S1-newprompt | resume | 0 | completed | Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-S1-noprompt | resume | 1 | - | - | no | - | Error: No deferred tool marker found in the resumed session. Either the session was not de |
| r-S1-stdin-sj | resume | 0 | - | - | no | - | - |
| r-parallel | resume | 0 | tool_deferred | Read | no | - | - |
| r-sj-closed-closed | resume | 0 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| r-sj-open-open | resume | -9 | completed | Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| t-none | halt | 0 | completed | Read>Write>Read | yes | DONE HYDRANGEA RESUME SPIKE ALPHA | - |
| warmup | cold | 0 | completed | - | no | ok | - |

Step loop `s-loop` (one tool call per --resume hop):

| hop | rc | terminal reason | deferred tool | first_block_start (s) | exit (s) |
|---|---|---|---|---|---|
| 0 | 0 | tool_deferred | Read | 1.7449 | 2.0239 |
| 1 | 0 | tool_deferred | Write | 1.5491 | 4.4181 |
| 2 | 0 | tool_deferred | Read | 2.1952 | 2.354 |
| 3 | 0 | completed | - | 1.7681 | 2.3999 |

## Latency (seconds since spawn)

### lat-cold (n=10, 429-retries=0), seconds since spawn

| marker | n | median | p90 | min | max |
|---|---|---|---|---|---|
| first_line | 10 | 0.450 | 0.599 | 0.273 | 0.614 |
| first_block_start | 10 | 1.175 | 1.366 | 0.904 | 1.367 |
| first_delta | 10 | 1.175 | 1.366 | 0.904 | 1.367 |
| first_assistant | 10 | 1.176 | 1.367 | 0.905 | 1.369 |
| first_text_delta | 10 | 1.175 | 1.366 | 0.904 | 1.367 |
| result | 10 | 1.210 | 1.407 | 0.957 | 1.416 |
| exit | 10 | 1.226 | 1.430 | 0.978 | 1.456 |

### lat-resume (n=10, 429-retries=0), seconds since spawn

| marker | n | median | p90 | min | max |
|---|---|---|---|---|---|
| first_line | 10 | 0.431 | 0.558 | 0.217 | 0.637 |
| first_block_start | 10 | 1.141 | 1.291 | 0.909 | 1.349 |
| first_delta | 10 | 1.348 | 1.480 | 1.109 | 1.489 |
| first_assistant | 10 | 1.409 | 1.713 | 1.110 | 1.843 |
| first_text_delta | 10 | 2.073 | 2.361 | 1.790 | 2.509 |
| first_tool_use_start | 10 | 1.409 | 1.713 | 1.110 | 1.843 |
| first_tool_use | 10 | 1.529 | 1.850 | 1.265 | 1.971 |
| result | 10 | 2.165 | 2.471 | 1.879 | 2.619 |
| exit | 10 | 2.190 | 2.493 | 1.908 | 2.633 |

### lat-fresh (n=10, 429-retries=0), seconds since spawn

| marker | n | median | p90 | min | max |
|---|---|---|---|---|---|
| first_line | 10 | 0.401 | 0.580 | 0.269 | 0.621 |
| first_block_start | 10 | 1.121 | 1.313 | 0.920 | 1.484 |
| first_delta | 10 | 1.273 | 1.545 | 1.093 | 1.683 |
| first_assistant | 10 | 1.275 | 1.547 | 1.094 | 1.686 |
| first_text_delta | 10 | 1.966 | 2.190 | 1.771 | 2.422 |
| first_tool_use_start | 10 | 1.276 | 1.547 | 1.094 | 1.687 |
| first_tool_use | 10 | 1.406 | 1.646 | 1.232 | 1.784 |
| result | 10 | 2.062 | 2.276 | 1.843 | 2.511 |
| exit | 10 | 2.076 | 2.291 | 1.868 | 2.524 |

429 retries across all runs: 0
