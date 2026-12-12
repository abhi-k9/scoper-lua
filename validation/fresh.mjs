// Exercise the Fresh adapter with controlled prompt events and process timing.
// Run with Node 22.18+ (built-in TypeScript support). No editor installation needed.
import assert from "node:assert/strict";

let pick, prompt, suggestions, opened;
let cwd = "/project";
const handlers = {};
const jobs = [];
globalThis.registerHandler = (_, fn) => { pick = fn; };
globalThis.getEditor = () => ({
  getCwd: () => cwd,
  registerCommand() {},
  on(name, fn) { handlers[name] = fn; },
  openFile(path) { opened = path; },
  startPrompt(_, type) { prompt = type; },
  setPromptSuggestions(items) { suggestions = items; },
  setStatus(message) { assert.fail(message); },
  spawnProcess(_, args) {
    const { promise, resolve } = Promise.withResolvers();
    const job = {
      args,
      killed: false,
      finish(result) {
        resolve({ exit_code: 0, stdout: JSON.stringify({ protocol: 1, ok: true, result }) });
      },
    };
    jobs.push(job);
    promise.kill = () => { job.killed = true; };
    return promise;
  },
});
await import("../adapters/fresh/scoper.ts");
const confirm = input => handlers.prompt_confirmed({ prompt_type: prompt, input });

// A result arriving after early confirmation must never refill the closed prompt.
const stale = pick();
confirm("unknown");
assert.ok(jobs[0].killed);
jobs[0].finish({ names: ["stale"] });
await stale;
assert.deepEqual(suggestions, []);

const current = pick();
jobs[1].finish({ names: ["render"] });
await current;
confirm("render");
assert.ok(jobs[2].args.includes("render"));
jobs[2].finish({ records: Array.from({ length: 500 }, (_, i) => ({ path: "src/" + i })) });
await new Promise(resolve => setImmediate(resolve));
assert.equal(suggestions.length, 200);
handlers.prompt_changed({ prompt_type: prompt, input: "SRC/499" });
assert.deepEqual(suggestions.map(item => item.value), ["src/499"]);
confirm("src/499");
assert.equal(opened, "src/499");

const moved = pick();
cwd = "/other";
jobs[3].finish({ names: ["wrong workspace"] });
await moved;
assert.deepEqual(suggestions, []);
console.log("Verified Fresh prompt cancellation, workspace changes, filtering and file selection");
