# Project Naming — Working Notes

> Status: **OPEN / undecided.** Exploration paused to revisit later.
> Domain/trademark data below was checked **2026-06-16** and is time-sensitive — re-verify before buying anything.

## Goal
Rename the OS from **MyOS** to something stronger. Anchor idea: the **HAL** theme,
which is already coherent because the project ships a **HAL Script** language
(`HALSCRIPT.md`, the `halscript` module, the `hal`/`run` shell commands). So a
HAL-rooted name reads as one system, not "MyOS that contains HAL Script."

## Constraints we settled on
- **Not Unix/Linux-flavored.** This is a *from-scratch* kernel, so `-ix`/`-ux`/`-nix`
  suffixes (halix, halux, halnix) are out — they imply a *nix clone and mislead.
- **Discoverability matters.** Plain "halos" collides hard with the **Halos citrus brand**
  (The Wonderful Company) and the **Halo game franchise** → bad SEO, hard to find.
- **Owning the canonical domain is a plus.** `halos.com` is **already taken by someone
  else**, so any `halos`-based name permanently leaks intuitive traffic to a stranger.

## Trademark (not legal advice)
- **No existing operating system named HALOS** — clear in the OS space.
- "HALOS" trademarks exist but in **unrelated classes**: citrus fruit (The Wonderful Co.),
  surveillance/DAM (Halo Technologies, IE), automotive AV safety (NVIDIA "Halos"),
  eyewear (cancelled 2014). None registered for OS/general software.
- For a personal/open-source project: **non-issue.** If ever commercialized, do a proper
  USPTO TESS search in Nice **Class 9** (software) and/or consult an attorney.

## Styling ideas floated
- `hal.os` — slick wordmark (reads "HAL · OS"). NOTE: `.os` is **not a real TLD**, so it's
  display-only. Internal slug must be dot-free (`halos`).
- `HALAIOS` / `hal·ai·os` — HAL + AI + OS, leans into the "AI-powered OS" tagline.

## Domain availability snapshot (2026-06-16)

### "halos" family
| Domain | Status |
|---|---|
| halos.com / .dev / .io / .sh / .org / .app | **taken** |
| halos.so (`.so` = shared-object binary — nice OS pun) | available |
| halos.rs (`.rs` = Rust) | available |
| halos.systems / halos.computer / halos.run / halos.codes | available |
| halos.ai / hal.ai | taken |
| intohalos.com / usehalos.com / joinhalos.com / runhalos.com | available |
| gethalos.com / tryhalos.com / gohalos.com | taken |

### Unique / coined candidates
| Name | Idea | Domains |
|---|---|---|
| **halaios** | HAL+AI+OS | **whole sweep open**: .com, .ai, .dev, .io, .so, .rs |
| **halcyon** | real word (calm/idyllic), HAL hidden in front | halcyon.* taken; **halcyonos.dev / .so available** |
| **halite** | real word (a mineral), HAL embedded | halite.dev / .rs available (.io taken). Note: defunct Two Sigma "Halite" AI contest |
| **hal9** | HAL 9000, keeps HAL loud + sci-fi | hal9.dev available |
| **halora** | invented, soft, HAL root | halora.dev available (.ai taken) |
| **halia** | short coinage | halia.dev available (.ai taken) |
| **monos** | "mono" → nods to the *monolithic* kernel (2001 monolith) | monos.so available (.dev taken) — off-HAL |
| **daisyos** | what HAL sings as it's shut down | daisyos.dev available — deep cut, off-HAL |

## Finalists + tradeoffs (where we left it)
| Name | Best domain | Trade |
|---|---|---|
| **halaios** | halaios.ai + halaios.com | Own everything incl. `.ai`; unique; but "AI" is aspirational today and slightly less obvious to say |
| **halcyon** | halcyonos.dev / .so | Most brandable/evocative; HAL is a quiet easter egg; own your canonical |
| **halite** | halite.dev | Real word, HAL in plain sight, pronounceable, neutral |
| **hal9** | hal9.dev | Keeps HAL literal + sci-fi, unmistakably original |
| **halos / hal.os** | halos.so or halos.rs | Cleanest read, but crowded brand & `halos.com` leaks traffic |
| **intohalos.com** | (the .com itself) | Available `.com` + "step into halos" ring, but never owns `halos.com`, SEO collision remains |

**Assistant's recommendation at pause:** if the AI direction is real → **halaios**
(own the whole namespace). If you want a polished, findable, own-your-canonical brand
→ **halcyon** (`halcyonos.dev`). `intohalos.com` is usable but the weakest because the
bare name leaks.

## When we resume: the rename is mechanical
Pick a **display name** (e.g. `hal.os`, `HALAIOS`, `Halcyon`) and a dot-free **slug**
(e.g. `halos`, `halaios`, `halcyon`). Then choose scope:

1. **Branding only** — boot banner + `welcome`/`about`/`sysinfo` strings in `src/main.rs`
   and `src/shell.rs`, README/docs titles. No build changes.
2. **Full code rename** — also:
   - `Cargo.toml` package name `myos` → `<slug>`
   - `x86_64-myos.json` → `x86_64-<slug>.json` (+ `.cargo/config.toml` `build.target`)
   - bootimage artifact `bootimage-myos.bin` → `bootimage-<slug>.bin` (Makefile, docs)
   - all docs (README.md, WINDOWS.md, HALSCRIPT.md)
   - rebuild + reboot in QEMU to verify
3. **Full + GitHub repo** — `gh repo rename <slug>` (updates remote URL; GitHub auto-redirects old name). Also update references to "MyOS" in the bootloader epic/issues (#1–#10).

## Related open thread
- The **bootloader epic** (issues #1–#10, milestone "Custom BIOS Bootloader") and
  `THE_BOOTSTRAPPERS_TALE.md` (offered, not yet committed) both reference "MyOS" and
  would inherit the new name.
