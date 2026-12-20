// Exercise the Fresh adapter with controlled prompt events and process timing.
// Run with Node 22.18+ (built-in TypeScript support). No editor installation needed.
import assert from "node:assert/strict";

let pick, prompt, suggestions, opened, status;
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
  setStatus(message) { status = message; },
  spawnProcess(_, args) {
    const { promise, resolve } = Promise.withResolvers();
    const job = {
      args,
      killed: false,
      fail() {
        resolve({ exit_code: 5, stdout: "", stderr: "scoper missing" });
      },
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
assert.equal(status, undefined);

// A late scope event must neither cancel the file request nor treat a
// filename as the name of a scope. Closed prompts ignore duplicate events.
const restart = pick();
const scopeType = prompt;
jobs[4].finish({ names: ["shared"] });
await restart;
confirm("shared");
handlers.prompt_cancelled({ prompt_type: scopeType });
assert.equal(jobs[5].killed, false);
jobs[5].finish({ records: [{ path: "shared" }] });
await new Promise(resolve => setImmediate(resolve));
handlers.prompt_confirmed({ prompt_type: scopeType, input: "shared" });
assert.equal(jobs.length, 6);
confirm("shared");
assert.equal(opened, "shared");
opened = null;
confirm("shared");
assert.equal(opened, null);

const failure = pick();
handlers.prompt_cancelled({ prompt_type: scopeType });
assert.equal(jobs[6].killed, false);
jobs[6].fail();
await failure;
assert.match(status, /scoper missing/);
const last = pick();
jobs[7].finish({ names: ["render"] });
await last;
cwd = "/moved";
handlers.prompt_changed({ prompt_type: prompt, input: "render" });
assert.deepEqual(suggestions, []);
confirm("render");
assert.equal(jobs.length, 8);
console.log("Verified Fresh prompt ownership, cancellation, workspaces, filtering and failures");
