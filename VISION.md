# HALOS — Vision

> Working name **HALOS** (naming still open — see [NAMING.md](NAMING.md)).
> This is the north star the roadmap builds toward, not a spec.

## The one-line thesis
**An OS where the LLM isn't an app — it's a kernel primitive. The system has a mind
underneath, everything can call it, and the whole thing wears a 1982 face.**

`HAL` was an intelligent computer that *was* the ship's OS. HALOS takes that literally:
classic operating systems manage CPU, memory, and disk as resources — **HALOS also
manages *intelligence* as a resource** (model context, inference scheduling,
capabilities). That reframing is the differentiator; the other pillars fall out of it.

## The four pillars

### 1. AI as a first-class OS primitive
- `infer()` lives next to `read()`/`write()` in the syscall table. The shell, HALScript,
  and every plugin call into **one OS-managed model**.
- **Unknown input → ask HAL.** A system-wide intent fallback (the real version of today's
  hardcoded `ai` command).
- **Self-explaining OS.** Kernel state is exposed to the model: *"why did process 3 crash?"*
  → HAL reads the panic log and answers.
- **Tool-use at the OS level.** Plugins register functions the model may call, gated by
  capabilities (pillar 2).
- **Honest staging.** The kernel today is soft-float / no-SSE / 128 MB — hostile to
  inference. So: design the **ABI first** (stub/offload the backend), then enable SIMD and
  run a *tiny* CPU model to prove the path, then scale as small models improve. **Build the
  framework around intelligence; model quality scales in later.**

### 2. Plugin-everything (microkernel + capabilities)
- Keep a **tiny core** (scheduler, memory, AI service, plugin loader). Push **networking,
  UI, filesystems, drivers** out into plugins.
- Plugin boundary: start with **HALScript plugins** (easy, safe), grow into a **WASM
  runtime** (sandboxed, language-agnostic — the modern standard, already a README goal).
- **Capability-based security**: a plugin — or the LLM acting on your behalf — only gets the
  powers you grant (a file, a socket, a device). The right model for a safe *agentic* OS.

### 3. HALScript v2 — one language that scales, AI-native by design
- **Not two languages.** One language, two strictness levels via **gradual typing**:
  dynamic/REPL by default, progressively hardened with types + modules for big apps.
- **The unique part:** the model is a *language primitive*. Program **holes** (`???`) and
  **intent-defined functions** are resolved through the AI syscall and cached. HALScript is
  unique *because* the OS has a mind — it only makes sense here.

### 4. The face — "looks like 1982, thinks like 2026"
- Shell personality is a **skin/plugin**. Lead with the retro hook: boot to a **`READY.`**
  prompt where HALScript is the immediate-mode "BASIC" — except it's AI-backed. A keypress
  **summons HAL**. *Looks like a PET; answers like HAL 9000.*
- Modern TUI / windowed UI are just other skins on the same core.

## What sets it apart (the defensible three)
1. **Intelligence as a first-class, scheduled, capability-gated OS resource** — architectural, not a bolted-on chatbot.
2. **A language that's AI-native by design** — HALScript only makes sense because the kernel has a model.
3. **Retro-future identity** — an emotional, memorable brand in a field of sterile chatbots.

## The trap to avoid
Spending two years on inference plumbing and never shipping the *experience*. Invert it:
build the **ABI + plugin system + language + retro face** with a stub/tiny model behind the
curtain, get the end-to-end *feel* working, then swap in better models over time. **Ship the
vision at low fidelity early.**

## Suggested first move
Smallest change that proves the thesis: **design the AI syscall ABI and route the existing
`ai` command through it** (even with a stubbed backend). Everything else hangs off that interface.

## Related
- [NAMING.md](NAMING.md) — the (HAL-themed) name decision, still open.
- Bootloader epic (issues #1–#10) — going fully from-scratch underneath all of this.
