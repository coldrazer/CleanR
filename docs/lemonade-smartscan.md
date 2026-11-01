# Smart Scan and Lemonade

## What Smart Scan is

Smart Scan is the one click entry point in CleanR. It checks cleanup,
protection, performance, apps, and files before anything is touched, then
hands the per module results to the cleaning flow.

The main Smart Scan code lives in:

- `Sources/CleanR/Views/SmartScan/SmartScanView.swift`
- `Sources/CleanR/Views/SmartScan/SmartScanCleanup.swift`

## How Smart Scan was built

Smart Scan's code was first written using Lemonade, AMD's local first
runtime for running AI applications on a PC, running locally.

That Lemonade drafted code was then transposed through various other AI
models to fix and improve it. The final Smart Scan code lives in CleanR.

No specific Lemonade model, prompt, or other model is named here, because
those details were not recorded in this note. Add them only if they can be
stated accurately.

## What this note does not claim

This note does not claim that Smart Scan calls Lemonade at runtime.
Smart Scan does not integrate a Lemonade server or Lemonade API at runtime
in the current code. Lemonade's role in Smart Scan was in authoring the
code, not in running it.

## License

CleanR is licensed under Apache 2.0. See `LICENSE`.
