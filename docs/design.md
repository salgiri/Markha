# Markha design

The full design language comes after the owner's references (pending). This file already holds the
decisions that bind every screen.

## Baseline

Every screen follows the global `no-generic-design` rules (owner mandate 2026-12-03). Where this file
is silent, those rules hold.

## Approved exceptions

### Native controls (owner, 2026-12-05)

Markha uses the platform's own controls: SwiftUI controls on macOS 26, WinUI 3 (Fluent) controls on
Windows. This overrides "no system controls" (`~/.claude/CLAUDE.md` §8, `no-generic-design` §8.3) for
this project.

**Why:** Markha is a native desktop utility, not a web product. On macOS the system controls carry
Liquid Glass, keyboard and accessibility behaviour, and the look people expect from a Mac app;
redrawing them would fight the platform and age badly with each OS release. The same holds for
Fluent on Windows.

**Limits:** native controls are styled through one theme per platform (accent, sizes, spacing), never
left as unconsidered defaults. Everything else in the baseline still applies: one accent, no emoji in
chrome, no ALL-CAPS labels, rows not cards, sentence case, status in words.

## Brand mark (owner, 2026-12-05)

The owner's hand-drawn cloud with an "M" (`logo/logotype.svg`) is Markha's mark; the same cloud
with "!" (`logo/attention.svg`) means something needs the person. `scripts/make-icons-macos.sh`
makes every Mac icon from these two files; never redraw the mark by hand.

- **App icon:** the mark in `#D6EBFF` on `#1C7EF5` (the colours of v1's icon), on Apple's macOS
  grid: 824-pt body with a 185 corner on a 1024 canvas, mark 640 wide, centred.
- **Menu bar:** template images 25 × 16 pt, tinted by macOS. The mark normally; the attention mark
  while a cloud has an error or held-out files, or Markha cannot run. Syncing, pausing and a
  pending full check keep the plain mark; the popover says what is happening.
- Per-cloud state inside the app stays in words plus SF Symbols (`CloudText.swift`).

## Cloud state colours (owner, 2026-12-05)

Every cloud's symbol carries its state in colour, always next to the words: green when it is up to
date or syncing, orange when files are held out or a full check is pending, red when it stopped,
grey when paused. System colours (`.green`, `.orange`, `.red`), so light and dark both work. The
heading text turns orange or red only when the person has something to do.

## Audience

Public, open source on GitHub, for anyone who syncs Mail.ru, Yandex Disk or other clouds on a Mac or
PC; the owner is one of them. Onboarding must work for someone who has never heard of rclone, and
every failure message must say what to do next.
