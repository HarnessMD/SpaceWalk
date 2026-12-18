# Local model: the on-device planner runtime

Code: `Sources/JevMac/LocalModel/` (`LocalModel.swift` is the protocol, `HelperLocalModel.swift` the runtime), `Resources/LocalModel/planner_helper.py` (the helper process), `Sources/jev-cua/Commands/LocalModelCommand.swift` (the timing command).

The agent panel uses it through `LocalModelPlanner` for requests the trained command picker flags as several steps (see "Trained models" below).

## What it does

A small tool-calling model, Google FunctionGemma 270M at 4 bits, runs on the Mac and answers one question: which workflows does this request ask for, and with which words in their slots. The answer is JSON, and the ids in it can only be ones the caller allowed, or `none`.

```swift
let model: LocalModel = HelperLocalModel()          // paths from LocalModelConfig.resolve()
try await model.load()                              // at app launch
try await model.prewarm(prefix: wordsEveryPromptStartsWith)   // when the talk key goes down
let reply = try await model.generate(prompt: prompt, allowedIds: ["file.open", "file.reveal"],
                                     options: LocalModelOptions(slots: ["file.open": ["file"], "file.reveal": ["file"]]))
reply.json        // {"steps":[{"id":"file.open","slots":{"file":"budget"}}]}
reply.confidence  // the model's probability for the ids and slot names it chose
reply.timeline    // where the milliseconds went
```

Cancelling the task that called `generate` stops the model at its next token and throws `CancellationError`. `cancel()` does the same for a caller that does not hold the task.

## The runtime, and why it is a helper process

**Chosen: a helper process running MLX through `mlx-lm`, reached over a Unix socket.** The app starts it at launch, it loads the weights and answers one warm-up request, then waits. It serves the process that started it and no other, and it exits when that socket closes, so a quit or a crash never leaves it behind.

Why not MLX inside the app (the `mlx-swift` package):

- MLX needs its Metal shaders compiled. The [mlx-swift README](https://github.com/ml-explore/mlx-swift/blob/main/README.md) says SwiftPM on the command line cannot build them and the build has to go through Xcode or `xcodebuild`. This Mac has the Command Line Tools only: `xcrun -f metal` finds no compiler. Checked 2026-12-18; Xcode was not installed for this.
- `Package.swift` allows no third-party dependencies, so that a build needs no network. `mlx-swift` plus its language-model package would add several, and every CI build on this Mac would compile MLX's C++ core.
- Not tried: building `mlx-swift` and borrowing the `mlx.metallib` that ships inside the `mlx` Python wheel of the same version.

Why not llama.cpp's `llama-server`: it is a small native binary with grammars built in, which suits shipping. But the weights and the LoRA adapter from the planner bench are in MLX format, and turning the adapter into GGUF needs a PyTorch toolchain. It was not measured here.

What a helper process gives besides: the model's memory is one number that can be read and capped, a hung model can be killed, and the Swift side does not change if the helper is replaced.

**What this does not solve: shipping.** The helper needs a Python with `mlx-lm` (about 350 MB installed). That is fine for development and for measuring, and wrong for a download. Before release the helper should become a native binary that speaks the same protocol: MLX Swift built on a Mac that has Xcode, or `llama-server` behind a thin shim. Only `planner_helper.py` is replaced.

## Where the files live

Weights are never in the repository or the app bundle.

| What | Default path | Environment variable |
|---|---|---|
| Model (`config.json`, `model.safetensors`, `tokenizer.json`), 184 MB | `~/Library/Application Support/SpaceWalk/Models/functiongemma-270m-it-4bit/` | `SPACEWALK_PLANNER_MODEL` |
| LoRA adapter (`adapter_config.json`, `adapters.safetensors`), used when present | `~/Library/Application Support/SpaceWalk/Models/functiongemma-270m-planner-lora/` | `SPACEWALK_PLANNER_ADAPTER` |
| Python with `mlx-lm` | `~/Library/Application Support/SpaceWalk/Runtime/planner/bin/python3` | `SPACEWALK_PLANNER_PYTHON` |
| Helper script | the app's `Resources/LocalModel/planner_helper.py`, else `./Resources/LocalModel/planner_helper.py` | `SPACEWALK_PLANNER_HELPER` |

The models folder is the one the Decision 2.0 models already use. The app does not download the planner model yet. When it does, it should follow `Decision2ModelStore`: a pinned revision of [mlx-community/functiongemma-270m-it-4bit](https://huggingface.co/mlx-community/functiongemma-270m-it-4bit) with a checksum for each file, into the folder above, and the Gemma Terms of Use kept beside the weights. That repository is gated: a download needs the licence accepted on Hugging Face, so the app will likely need its own copy to fetch from. `scripts/bundle.sh` does not copy `Resources/LocalModel/` into the app yet.

`LocalModelConfig.firstMissing()` names the first file that is not there, in words for the person.

## How the answer is kept to the allowed ids

The model writes one JSON line for each step, the format the planner bench trains: `{"id":"file.open","slots":{"file":"budget"}}`, or `{"id":"none"}`.

- Every line the caller allows is turned into tokens and put in a tree: each allowed id, alone and with each of its slot names, and `none`. While the model is inside the tree it may only pick a token the tree has there (a logit mask). Where only one token is possible it is not asked at all.
- After a slot name the model writes the value freely. The line is closed as soon as it parses as JSON. A value longer than `maxValueTokens` ends the answer.
- After a complete line the model may only start another line or stop.
- A line cut short keeps its id and what can be saved of its slots, and the reply says `repaired`. `HelperLocalModel` drops any step whose id is not in the list, so the promise holds on both sides of the socket.

This guarantees a legal id. It does not make the id the right one: that is the adapter's job.

## Why the first token is fast

- **Loaded and warmed at launch.** The first request through a fresh MLX process waited about 0.8 s while Metal built kernels. The helper runs two throwaway requests before it says it is ready.
- **The prompt's fixed start is read once.** The helper keeps the model's state for the last prompt and reuses the part a new prompt shares with it. `prewarm(prefix:)` on key-down puts the instruction there and wakes the GPU with one pass.
- **One pass for the prompt and the line's opening.** The tokens that cannot vary (`{"id":"`) go through with the prompt.
- **The chat template is rendered once.** Rendering it for each request cost 10 to 60 ms.
- **MLX's buffer cache is limited** to 64 MB (`LocalModelConfig.cacheMB`). With no limit it reached 1.2 GB after ten requests. MLX holds the limit loosely: 67 to 111 MB was measured.

Prompts over 512 tokens lose the reuse: FunctionGemma's sliding-window layers cannot give back part of their state once it is full.

## The protocol

JSON lines over the socket, both ways. The socket is made in the temporary folder with access for this user only, and removed as soon as the app has connected.

| To the helper | Reply |
|---|---|
| `{"op":"generate","id":7,"prompt":"…","allowed":["a.b"],"slots":{"a.b":["x"]},"allow_none":true,"max_tokens":96,"max_steps":4,"max_value_tokens":32,"raw":false}` | `{"id":7,"event":"first_token","at_ms":41.2}` then `{"id":7,"event":"done","steps":[…],"text":"…","end":"eos","confidence":0.97,"repaired":false,"ms":{"queued":…,"tokenized":…,"first_token":…,"first_id":…,"first_step":…,"total":…},"prompt_tokens":104,"cached_tokens":37,"out_tokens":12}` |
| `{"op":"prewarm","id":8,"prefix":"…"}` | `{"id":8,"event":"done","prefix_tokens":37,"ms":{"total":…}}` |
| `{"op":"cancel","id":7}` | none of its own: request 7 ends with `"end":"cancelled"` |
| `{"op":"stats","id":9}` | `{"id":9,"event":"done","rss_peak_mb":…,"mlx_active_mb":…,"mlx_peak_mb":…,"mlx_cache_mb":…}` |
| `{"op":"shutdown","id":10}` | `{"id":10,"event":"done"}`, then the helper exits |

On start the helper sends `{"event":"ready","pid":…,"import_ms":…,"weights_ms":…,"warm_ms":…}`, or `{"event":"error","message":"…"}`. `prompt` is the user's turn and the helper wraps it in the model's chat markers; `"raw":true` sends it as written.

## The timeline

Every call returns a `LocalModelTimeline`, and `HelperLocalModel(log:)` hands the same numbers to a log as `local_model_load`, `local_model_prewarm` and `local_model_generate`. It holds times and counts only, never the request's words.

- `first_token_ms`, `total_ms`: on the app's clock, from writing the request to the socket.
- `model_queued_ms`, `model_tokenized_ms`, `model_first_token_ms`, `model_first_id_ms`, `model_first_step_ms`, `model_total_ms`: on the helper's clock, from reading the request.
- `prompt_tokens`, `cached_tokens`, `out_tokens`.

"First token" here is the first token the model had to choose. `first_id` is when the first step's workflow is known, which is the earliest a planner could act.

## Measuring

```sh
swift build --product jev-cua
.build/debug/jev-cua local-model --model <model folder> --python <python with mlx-lm> [--adapter <folder>|none] \
    [--runs 50] [--gap-ms 1000] [--keydown] [--timeline] [--json]
```

It reads `fixtures/local-model/cases.jsonl`: 50 requests from the planner bench's test set (26 single workflows, 12 chains, 12 with no right answer), each with 6 to 12 candidate workflows, in the bench's compact prompt. `--gap-ms` waits between requests, as real use does. `--keydown` calls `prewarm` after each wait.

MLX needs the GPU. A sandbox that hides Metal fails with "No Metal device available"; run the command outside it.

## Measured, 2026-12-18

On the maintainer's Mac: M1, 8 GB, macOS 26. Debug build of `jev-cua`, mlx 0.33.0, mlx-lm 0.32.2. 50 requests for each row, about 112 prompt tokens of which 37 were ready from the call before. Times are in ms on the app's clock, median then 95th percentile.

**These were taken while the planner bench was training its adapter on the same GPU** (load average 7 to 19). A quiet Mac should do better; that was not measured.

| Run | First token | First id known | First step done | Whole answer |
|---|---|---|---|---|
| Base model, back to back | 101 / 175 | 101 / 176 | 101 / 176 | 119 / 213 |
| Base model, 1 s apart | 129 / 282 | 129 / 282 | 129 / 282 | 154 / 296 |
| Base model, 1 s apart, prewarm on key-down | 105 / 169 | 105 / 175 | 105 / 175 | 125 / 225 |
| Adapter checkpoint, back to back | 119 / 186 | 223 / 338 | 261 / 563 | 306 / 956 |
| Adapter checkpoint, 1 s apart, prewarm on key-down | 147 / 396 | 268 / 677 | 413 / 1354 | 524 / 1640 |

- **Cold load:** 5.5 to 9.3 s from starting the helper to ready, most runs under 7 s. Of that, importing Python's libraries is 2.2 to 3.7 s, the tokenizer 1.8 to 3.9 s, the warm-up 0.7 to 1.4 s and the weights 0.1 to 0.3 s. It happens once, at launch, off the main thread.
- **Prewarm on key-down:** 31 ms median with the base model, 142 ms with the adapter.
- **Cancel:** the model stopped 33 to 211 ms after the cancel.
- **Memory:** 457 to 481 MB footprint for the helper process, 328 to 381 MB resident at peak. On the GPU: 156 MB held (172 MB with the adapter), 317 to 332 MB at peak, 67 to 111 MB kept for reuse.
- **Answers:** 250 of 250 held only allowed ids or `none`; none needed repair.

What the rows mean:

- The base model has not been tuned and answers `none` to everything, in 5 tokens. Its rows show the floor: reading the prompt and choosing once.
- The adapter rows used a copy of the bench's adapter taken part way through training (about 3,300 of 4,803 steps), loaded beside the weights, not merged into them. It answers for real, 15 tokens on average, so its rows are closer to what the app will see. They say nothing about accuracy: that is the bench's report.
- The first token is inside the 100 to 300 ms goal in every row at the median. With real answers the first workflow id is known at 223 to 268 ms, and the whole answer takes 0.3 to 0.5 s at the median and over 1 s at the 95th percentile, on a busy GPU.

Where the rest of the time goes, and what would cut it (none of it done here):

- Each token of an id is one pass through the model, roughly 20 ms here. Scoring every allowed id in one batched pass would make the id cost one pass.
- Merge the adapter into the weights (`mlx_lm fuse`), so no layer runs twice.
- Measure again on a quiet GPU, and with the finished adapter, before deciding anything on these numbers.

## Trained models: the command picker and the planner

Cloud-trained on Modal by ml-train (`hive/projects/ml-train`, its `INTEGRATION.md` is the contract). Code: `Sources/JevCore/Router/CommandPicker.swift` (decision, slots, planner prompt), `PickerTokenizer.swift` (the XLM-R tokenizer in Swift), `Sources/JevMac/LocalModel/CoreMLCommandPicker.swift`, `LocalModelPlanner.swift`, `OnDeviceModels.swift`; the loop's side is `TypedLoop.pickFirst` and `planPicked`.

### Where the files go

One training run's folder, as ml-train exports it (`artifacts/current`), copied whole:

```
~/Library/Application Support/SpaceWalk/Models/trained/     or SPACEWALK_TRAINED_MODELS
  contract.json                 shortlist size, planner folder name
  schema.json                   slot types, enum spoken forms, descriptions (the planner's prompt)
  picker/Picker.mlpackage       Core ML, float16; labels.json; tokenizer/tokenizer.json
  planner-fg270m-4bit/          FunctionGemma 270M fine-tuned, MLX 4-bit; used before the base model when present
```

The compiled picker is cached in `~/Library/Caches/SpaceWalk/`. Weights are never in the repository or the bundle. **Without `trained/picker` the app behaves exactly as before**: no picker, no planner, nothing loaded.

### What the panel does with a request

1. At launch `OnDeviceModels.installed` finds the folder, loads and runs the picker once in the background, and starts the planner's helper. Until the picker is ready a request takes today's path.
2. The picker reads the whole final transcript before the rules (about 3 ms).
3. `multi_prob > 0.5`: the planner gets the request and the picker's top ids by `mention_probs` (`contract.json` `shortlist_size`: 12 for pass 1, 16 from pass 2) and its steps go to `StepRunner`. No planner, or no plan: today's path (the hosted model).
4. `none` is the most likely class: one "Failed:" line, nothing runs.
5. The best id at `none_threshold` (0.5, from `labels.json`) or above, with every slot read: one look, and the registry runs it (`TypedLoop.StepMode.picked`). Apps, Finder places, the site shortcuts and music go to the route that already runs them, with the user's words. A slot the tags missed is taken from the router's parser for the same id.
6. Below the threshold, a slot that cannot be read, or a workflow no registry runs on this screen: today's path, unchanged.

Slot words become the registries' values through `SlotResolver`, plus ml-train's rules: an enum's spoken form through `schema.json`, "menu dot pdf" as `menu.pdf`, a misheard app name matched to the training apps at 0.72. The planner's copied words are moved back onto the request's own words first (`PlannerSlots.snap`), as in training.

The timeline's `tier` is `picker` or `local_planner`, with `picker_ms` and `local_planner_ms` (time to the planner's first step). The log gets `picker` (id, probabilities, decision token; never the slots), `local_planner` and `picker_load`.

### Measuring

```sh
SPACEWALK_TRAINED_MODELS=<run folder> .build/debug/jev-cua picker-score --check          # tokens and answers vs ml-train's examples.json / reference.json
SPACEWALK_TRAINED_MODELS=<run folder> .build/debug/jev-cua picker-score <testset.jsonl> [--planner] [--json] [--wrong F]
```

A dry run: no look at the screen, no click, no hosted call. Requests the picker leaves to today's path are scored by the router's whole-command rules; what the rules cannot answer would go to the hosted model and is counted, not scored. `--planner` runs multi-step requests through the planner (needs `SPACEWALK_PLANNER_PYTHON` with `mlx-lm`, outside a sandbox that hides Metal). Core ML also needs a writable temporary folder.

Pass 1 files, M1 8 GB, load 3 to 4, 2026-12-19:

| Set | Decided on the Mac | Right (id) | Right (id and slots) | Wrong on the Mac | To the hosted model |
|---|---|---|---|---|---|
| testset-v1, 330 lines | 94.5% | 91.5% of all | 87.6% of all | 3.0% | 5.5% |
| ml-train chain test, 200 multi-step lines | 92.5% | 71.5% of all (step ids in order) | not scored | 21.0% | 7.5% |

- `--check`: token ids and offsets equal to `examples.json` on 4 of 4; the same id as PyTorch on 100 of 100 `reference.json` requests, confidence within 0.005.
- Decide time (tokenize, model, decision): 2.5 ms median, 3.5 ms 95th percentile. The planner's whole answer: 218 ms median, 350 ms 95th percentile.
- On testset-v1 the picker's `none` gave the "Failed:" line for 22 of the 30 requests with no right answer. What still goes to the hosted model: 13 below the threshold, 5 with a slot no parser read.
