# 📓 Zig-Lab notebook collection

[Setup guide](../doc/user.md#install) · [Cookbook](../doc/cookbook.md) · [Roman Urdu](../doc/roman-urdu.md)

## ▶️ Run a chapter

1. Follow the [installation steps](../doc/user.md#install) on Linux or WSL2. Register the native **Zig** kernel.
2. From the project root in the activated shell, start `python -m jupyterlab`. Open the **notebooks** folder and select a chapter. GitHub shows a preview only.
3. Choose **Zig** and run cells in order with **Shift + Enter**. To repeat a whole chapter, **Restart Kernel and Run All Cells**. Each chapter starts from an empty session.

Only run notebooks you trust. Zig cells run native code with your permissions.

## 🍳 Choose a recipe

| Chapter | Notebook | What to try |
| --- | --- | --- |
| 01 | [⚡ Hello, Zig](01-hello.ipynb) | Compare stdout, stderr and the result of a final expression |
| 02 | [🧠 State across cells](02-state.ipynb) | Create a point, reuse it, then mutate a counter |
| 03 | [🛡️ Changing types safely](03-type-changes.ipynb) | Changing a type can invalidate its old instances |
| 04 | [🎨 Rich notebook output](04-rich-output.ipynb) | Send seven kinds of output to the frontend |
| 05 | [🚀 Measure and optimize](05-performance.ipynb) | Compare the same loop in Debug and ReleaseFast |
| 06 | [✨ Formatting and completion](06-editor-tools.ipynb) | Format Zig without running it |
| 07 | [💬 Interactive input](07-input.ipynb) | Answer the prompts with **Ali**, **demo** and **dev** |
| 08 | [🧱 Persistent slots](08-slots.ipynb) | Store data under explicit names |
| 09 | [📦 Standalone Zig and comptime](09-standalone.ipynb) | Compare a standalone entry point with a wrapped notebook expression |
| 10 | [🩺 Diagnostics and recovery](10-diagnostics.ipynb) | Keep a helper function across compiler errors, a panic and a manual interrupt |
| 11 | [🏆 Prime counter](11-prime-counter.ipynb) | Count primes by trial division and render an HTML summary |
| 12 | [💰 Weekly budget](12-budget.ipynb) | Track amounts in whole rupees |

## ✅ What was verified

Each notebook was tested in a separate native Zig kernel on Linux with Zig 0.17.1. Saved outputs are examples from the test run. Timing, process details and compiler messages can vary. A verification note applies to the shipped example, not to later edits.

- **03 and 10** contain optional error exercises in Markdown so Run All can finish. These were executed separately and checked for the named errors. For the loop exercise, use **Interrupt Kernel** to stop it.
- **05 and 11** compile optimized code. The first build may take several minutes.
- **07** waits for replies in JupyterLab. Try `Ali`, `demo` and `dev`. Never enter a real password. The last example was also tested with input disabled.
- **12** adds expenses each time you run a purchase cell. Rerun the opening cell to reset the balance.
