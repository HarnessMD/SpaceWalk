#!/usr/bin/env python3
"""SpaceWalk's planner helper: one small MLX model behind a Unix socket.

The app starts this once at launch and talks to it in JSON lines (docs/local-model.md has the protocol).
It serves one client, the process that started it, and exits when that client goes away.

  planner_helper.py --socket <path> --model <mlx model folder> [--adapter <LoRA folder>]

Needs Python 3.10+ with mlx-lm. It makes no network call: the model is read from the folder given.
"""
import argparse
import json
import os
from pathlib import Path
import queue
import re
import resource
import socket
import sys
import threading
import time

now = time.perf_counter


class Trie:
    """Token sequences a line may start with. `end` is None inside a sequence, True where the line is
    complete JSON, False where a slot value begins and the model writes freely."""

    __slots__ = ("next", "end")

    def __init__(self):
        self.next, self.end = {}, None

    def add(self, tokens, end):
        node = self
        for t in tokens:
            node = node.next.setdefault(t, Trie())
        node.end = end


class Planner:
    def __init__(self, model_path, adapter_path, cache_mb=64):
        t0 = now()
        import mlx.core as mx
        from mlx_lm.models import cache as kv
        from mlx_lm.utils import load_model

        self.mx, self.kv = mx, kv
        self.timing = {"import_ms": round((now() - t0) * 1000, 1)}
        t0 = now()
        # MLX keeps freed buffers for reuse, with no limit of its own: over a gigabyte after a few requests.
        mx.set_cache_limit(cache_mb * 1024 * 1024)
        self.model, config = load_model(Path(model_path))
        if adapter_path:
            from mlx_lm.tuner.utils import load_adapters

            self.model = load_adapters(self.model, adapter_path)
        self.model.eval()
        mx.eval(self.model.parameters())
        self.timing["weights_ms"] = round((now() - t0) * 1000, 1)
        t0 = now()
        # The tokenizer is read with `tokenizers` and the chat template rendered once, here. Through
        # `transformers` the load took three times as long, and rendering for each request cost 10 to 60 ms.
        mark = "\u0000MARK\u0000"
        self.tok = None
        try:
            from tokenizers import Tokenizer

            self.fast = Tokenizer.from_file(os.path.join(model_path, "tokenizer.json"))
            self.pre, self.post = chat_shell(model_path, mark).split(mark)
        except Exception:  # an unusual tokenizer or template: the slow, certain way
            from mlx_lm.utils import load_tokenizer

            self.tok = load_tokenizer(Path(model_path))
            self.fast = self.tok._tokenizer.backend_tokenizer
            shell = self.tok.apply_chat_template([{"role": "user", "content": mark}], add_generation_prompt=True, tokenize=False)
            self.pre, self.post = shell.split(mark)
        ends = config.get("eos_token_id", [])
        self.eos = set(ends if isinstance(ends, list) else [ends])
        for name in ("<end_of_turn>", "<eos>", "<end_function_call>", "<|im_end|>", "<|endoftext|>"):
            i = self.fast.token_to_id(name)
            if i is not None:
                self.eos.add(i)
        self.newline = self.fast.encode("\n", add_special_tokens=False).ids[0]
        self.decode = lambda ids: self.fast.decode(ids, skip_special_tokens=False)
        self.cache, self.cached = None, []  # the KV cache and the tokens it holds
        self.timing["tokenizer_ms"] = round((now() - t0) * 1000, 1)
        t0 = now()
        self.warm_up()
        self.timing["warm_ms"] = round((now() - t0) * 1000, 1)

    def warm_up(self):
        """One request of the usual size and shape, thrown away. Without it the first real request waited
        about 0.8 s for Metal to build each kernel it had not used yet."""
        ids = ["file.open", "file.reveal", "app.open", "app.quit", "music.play", "music.pause", "web.search", "note.new"]
        slots = {"file.open": ["file"], "file.reveal": ["file"], "app.open": ["app"], "web.search": ["query"]}
        lines = "\n".join("%s(%s)" % (i, ", ".join(slots.get(i, []))) for i in ids)
        req = {"id": 0, "prompt": "Pick the workflow for each step of the request.\nWorkflows:\n" + lines + "\nRequest: open the budget file",
               "allowed": ids, "slots": slots, "max_tokens": 24, "_received": now(), "_started": now()}
        self.generate(req, lambda: False, lambda event: None)
        self.generate(dict(req, allow_none=False), lambda: False, lambda event: None)
        self.cache, self.cached = None, []

    # -- prompt -----------------------------------------------------------------------------------

    def encode(self, prompt, raw):
        if raw:
            return self.fast.encode(prompt, add_special_tokens=False).ids
        return self.fast.encode(self.pre + prompt.strip() + self.post, add_special_tokens=False).ids

    def reuse(self, ids):
        """Keeps the part of the cache that `ids` starts with. Returns how many tokens that is."""
        n = 0
        if self.cache is not None:
            top = min(len(ids) - 1, len(self.cached))
            while n < top and self.cached[n] == ids[n]:
                n += 1
        if n > 0 and self.kv.can_trim_prompt_cache(self.cache):
            self.kv.trim_prompt_cache(self.cache, len(self.cached) - n)
            self.cached = self.cached[:n]
        else:
            n = 0
            self.cache, self.cached = self.kv.make_prompt_cache(self.model), []
        return n

    def feed(self, tokens):
        """Runs `tokens` through the model. Returns the scores for the token after them, not yet computed."""
        mx = self.mx
        logits = self.model(mx.array(tokens)[None], cache=self.cache)[:, -1, :]
        self.cached += tokens
        return logits

    def prewarm(self, prefix, raw):
        """Loads the Metal kernels with one pass and, given the words every prompt starts with, keeps them cached."""
        mx = self.mx
        if prefix:
            a, b = self.encode(prefix + " a", raw), self.encode(prefix + " b", raw)
            n = 0
            while n < min(len(a), len(b)) and a[n] == b[n]:
                n += 1
            ids = a[:n]
        else:
            ids = self.encode("open the file", raw)[:8]
        if not ids:
            return 0
        if not prefix:  # nothing to keep: one pass on a cache of its own wakes the GPU
            mx.eval(self.model(mx.array(ids)[None], cache=self.kv.make_prompt_cache(self.model))[:, -1, :])
            return 0
        kept = self.reuse(ids + [0])
        if ids[kept:]:
            mx.eval(self.feed(ids[kept:]))
        else:  # the prefix is cached already: run its last token again, so the pass still happens
            self.kv.trim_prompt_cache(self.cache, 1)
            self.cached = self.cached[:-1]
            mx.eval(self.feed(ids[-1:]))
        return len(ids)

    # -- constrained decoding ---------------------------------------------------------------------

    def trie(self, allowed, slots, allow_none):
        lines = []  # (text, whether the line is complete there)
        for wid in allowed:
            head = json.dumps(wid, ensure_ascii=False)
            names = slots.get(wid)
            lines.append(('{"id":%s}' % head, True))
            if names is None:  # slots not given: any slot name may follow
                lines.append(('{"id":%s,"slots":{"' % head, False))
                continue
            if names:
                lines.append(('{"id":%s,"slots":{}}' % head, True))
            for name in names:
                lines.append(('{"id":%s,"slots":{%s:"' % (head, json.dumps(name, ensure_ascii=False)), False))
        if allow_none:
            lines.append(('{"id":"none"}', True))
        root = Trie()
        for (_, end), e in zip(lines, self.fast.encode_batch([t for t, _ in lines], add_special_tokens=False)):
            root.add(e.ids, end)
        return root

    def generate(self, req, cancelled, send):
        mx = self.mx
        t0 = req["_received"]
        ms = lambda: round((now() - t0) * 1000, 2)
        allowed = [str(a) for a in req.get("allowed") or []]
        root = self.trie(allowed, req.get("slots") or {}, req.get("allow_none", True))
        max_tokens = int(req.get("max_tokens", 96))
        max_steps = int(req.get("max_steps", 4))
        max_value = int(req.get("max_value_tokens", 32))  # a slot value longer than this is a model gone astray

        ids = self.encode(req["prompt"], bool(req.get("raw")))
        times = {"queued": round((req["_started"] - t0) * 1000, 2), "tokenized": ms()}
        kept = self.reuse(ids)

        def forced_run(node):
            """The tokens that must come next from `node`, and the node they lead to."""
            run = []
            while node.end is None and len(node.next) == 1:
                (t, node), = node.next.items()
                run.append(t)
            return run, node

        out, lines, line, conf, id_conf = [], [], [], 1.0, {}
        run, node = forced_run(root)
        pending = ids[kept:] + run  # the prompt and the line's fixed opening go through in one pass
        out += run
        line += run
        state = "head"  # head: inside the trie · value: free text · closed: the line is complete
        first, ended, value_len = True, "max_tokens", 0
        while True:
            if cancelled():
                ended = "cancelled"
                break
            logits = self.feed(pending)
            pending = []
            if state == "head" and node.end is None:
                options = sorted(node.next)
                scores = logits[0, mx.array(options)]
                probs = mx.softmax(scores)
                j = int(mx.argmax(scores).item())
                p = float(probs[j].item())
                conf *= p
                choice = [options[j]]
                node = node.next[options[j]]
                more, node = forced_run(node)
                choice += more
                id_conf[len(lines)] = id_conf.get(len(lines), 1.0) * p
            elif state == "closed" or (state == "head" and node.end is True):
                state = "closed"
                options = [self.newline] + sorted(self.eos)
                if len(lines) + 1 >= max_steps:
                    options = sorted(self.eos)
                j = int(mx.argmax(logits[0, mx.array(options)]).item())
                choice = [options[j]]
            else:  # a slot value: the model writes freely until the line is complete JSON
                state = "value"
                choice = [int(mx.argmax(logits[0]).item())]
                value_len += 1
                if value_len > max_value:
                    ended = "value_too_long"
                    break
            if first:
                first = False
                times["first_token"] = ms()
                send({"id": req["id"], "event": "first_token", "at_ms": times["first_token"]})
            if choice[0] in self.eos:
                ended = "eos"
                break
            out += choice
            pending = choice
            if choice[0] == self.newline and state == "closed":
                lines.append(line)
                run, node = forced_run(root)
                line, state, value_len = list(run), "head", 0
                out += run
                pending += run
            else:
                line += choice
                if state == "head" and node.end is True:
                    state = "closed"
                elif state == "head" and node.end is False:
                    state = "value"
                elif state == "value":
                    text = self.decode(line)
                    if "\n" in text or _complete(text):
                        state = "closed"
                if state != "head" and not lines:
                    times.setdefault("first_id", ms())
                if state == "closed" and not lines:
                    times.setdefault("first_step", ms())
            if len(out) >= max_tokens:
                break
        if line and ended != "cancelled":
            lines.append(line)
        times["total"] = ms()
        times.setdefault("first_id", times["total"])
        times.setdefault("first_step", times["total"])

        steps, repaired = [], False
        for tokens in lines:
            step, fixed = _parse(self.decode(tokens), allowed)
            repaired = repaired or fixed
            if step:
                steps.append(step)
        if not steps and ended != "cancelled":
            steps, repaired = [{"id": "none", "slots": {}}], True
        return {
            "id": req["id"], "event": "done", "steps": steps, "text": self.decode(out), "end": ended,
            "confidence": round(conf, 4), "id_confidence": [round(id_conf.get(i, 1.0), 4) for i in range(len(lines))],
            "repaired": repaired,
            "ms": times, "prompt_tokens": len(ids), "cached_tokens": kept, "out_tokens": len(out),
        }

    def stats(self):
        mx = self.mx
        return {
            "rss_peak_mb": round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1e6, 1),
            "mlx_active_mb": round(mx.get_active_memory() / 1e6, 1),
            "mlx_peak_mb": round(mx.get_peak_memory() / 1e6, 1),
            "mlx_cache_mb": round(mx.get_cache_memory() / 1e6, 1),
        }


def chat_shell(model_path, mark):
    """The model's chat template around one user turn that says `mark`, rendered the way `transformers` does."""
    import jinja2
    from jinja2.sandbox import ImmutableSandboxedEnvironment

    with open(os.path.join(model_path, "tokenizer_config.json")) as f:
        config = json.load(f)
    path = os.path.join(model_path, "chat_template.jinja")
    if os.path.exists(path):
        with open(path) as f:
            template = f.read()
    else:
        template = config["chat_template"]
    text = lambda v: v.get("content", "") if isinstance(v, dict) else (v or "")

    def refuse(message):
        raise jinja2.exceptions.TemplateError(message)

    env = ImmutableSandboxedEnvironment(trim_blocks=True, lstrip_blocks=True, extensions=["jinja2.ext.loopcontrols"])
    env.filters["tojson"] = lambda value, indent=None: json.dumps(value, ensure_ascii=False, indent=indent)
    env.globals.update(raise_exception=refuse, strftime_now=time.strftime)
    shell = env.from_string(template).render(
        messages=[{"role": "user", "content": mark}], add_generation_prompt=True, tools=None,
        bos_token=text(config.get("bos_token")), eos_token=text(config.get("eos_token")))
    if shell.count(mark) != 1:
        raise ValueError("the chat template does not wrap the text once")
    return shell


def _complete(text):
    try:
        return isinstance(json.loads(text), dict)
    except ValueError:
        return False


def _parse(text, allowed):
    """One line of output as a step. A line cut short keeps its id and whatever slots can be saved."""
    text = text.strip()
    if not text:
        return None, False
    for fix in ("", '"}}', "}}", "}"):
        try:
            o = json.loads(text + fix)
        except ValueError:
            continue
        if isinstance(o, dict) and isinstance(o.get("id"), str) and (o["id"] == "none" or o["id"] in allowed):
            slots = o.get("slots") if isinstance(o.get("slots"), dict) else {}
            return {"id": o["id"], "slots": {str(k): str(v) for k, v in slots.items() if v is not None}}, fix != ""
    m = re.match(r'\{"id":"([^"]+)"', text)
    if m and (m.group(1) == "none" or m.group(1) in allowed):
        return {"id": m.group(1), "slots": {}}, True
    return None, True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--adapter")
    ap.add_argument("--cache-mb", type=int, default=64, help="most memory MLX may keep for reuse")
    args = ap.parse_args()

    t_start = now()
    try:
        os.unlink(args.socket)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o177)  # the socket is this user's only
    server.bind(args.socket)
    os.umask(old)
    server.listen(1)

    # The app connects while the model loads; the backlog holds it.
    try:
        planner = Planner(args.model, args.adapter, args.cache_mb)
        error = None
    except Exception as e:  # reported over the socket, so the app can say why
        planner, error = None, f"{type(e).__name__}: {e}"
    t_loaded = now()

    server.settimeout(60)
    try:
        conn, _ = server.accept()
    except socket.timeout:
        os.unlink(args.socket)
        sys.exit(2)
    os.unlink(args.socket)  # one client only
    write_lock = threading.Lock()

    def send(obj):
        data = (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode()
        with write_lock:
            conn.sendall(data)

    if error:
        send({"event": "error", "message": error})
        sys.exit(1)
    send({"event": "ready", "pid": os.getpid(), "start_ms": round((t_loaded - t_start) * 1000, 1), **planner.timing, **planner.stats()})

    inbox, cancel = queue.Queue(), set()

    def reader():
        buf = b""
        while True:
            try:
                chunk = conn.recv(65536)
            except OSError:
                chunk = b""
            if not chunk:
                os._exit(0)  # the app went away
            buf += chunk
            while b"\n" in buf:
                raw, buf = buf.split(b"\n", 1)
                try:
                    req = json.loads(raw)
                except ValueError:
                    continue
                req["_received"] = now()
                if req.get("op") == "cancel":
                    cancel.add(req.get("id"))
                else:
                    inbox.put(req)

    threading.Thread(target=reader, daemon=True).start()

    while True:
        req = inbox.get()
        req["_started"] = now()
        op, rid = req.get("op"), req.get("id")
        try:
            if op == "generate":
                if rid in cancel:
                    send({"id": rid, "event": "done", "steps": [], "end": "cancelled", "ms": {"total": 0}})
                else:
                    send(planner.generate(req, lambda: rid in cancel, send))
            elif op == "prewarm":
                n = planner.prewarm(req.get("prefix"), bool(req.get("raw")))
                send({"id": rid, "event": "done", "prefix_tokens": n, "ms": {"total": round((now() - req["_received"]) * 1000, 2)}})
            elif op == "stats":
                send({"id": rid, "event": "done", **planner.stats()})
            elif op == "shutdown":
                send({"id": rid, "event": "done"})
                sys.exit(0)
            else:
                send({"id": rid, "event": "error", "message": f"unknown op: {op}"})
        except Exception as e:
            planner.cache, planner.cached = None, []
            send({"id": rid, "event": "error", "message": f"{type(e).__name__}: {e}"})
        cancel.discard(rid)


if __name__ == "__main__":
    main()
