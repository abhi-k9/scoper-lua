// Each prompt owns its workspace, child and results. Fresh can deliver a late
// cancellation after the next prompt (even of the same kind) has opened.
const editor = getEditor();
type ScoperPrompt = {
  id: string;
  kind: "scope" | "file";
  root: string;
  input: string;
  choices: string[];
  job?: ReturnType<typeof editor.spawnProcess>;
};
let active: ScoperPrompt | undefined;
let generation = 0;

function cancel() {
  const closed = active;
  active = undefined;
  closed?.job?.kill();
}

function suggest(prompt: ScoperPrompt) {
  const query = prompt.input.toLowerCase();
  const matches = [];
  // Allocate suggestion objects only for the visible page.
  for (const value of prompt.choices) {
    if (!query || value.toLowerCase().includes(query)) {
      matches.push({ id: value, text: value, value });
    }
    if (matches.length === 200) break;
  }
  editor.setPromptSuggestions(matches);
}

async function load(root: string, scope?: string) {
  cancel();
  const kind = scope === undefined ? "scope" : "file";
  const prompt: ScoperPrompt = {
    id: "scoper-read-" + kind + "-" + ++generation, kind, root, input: "", choices: [],
  };
  active = prompt;
  const title = kind === "scope" ? "Choose a Scoper scope" : "Open a scoped file";
  const args = scope === undefined ? ["scope", "list"] : ["files", "--scope", scope];
  if (editor.startPrompt(title, prompt.id) === false || active !== prompt) {
    if (active === prompt) cancel();
    return;
  }
  editor.setPromptSuggestions([]);
  try {
    prompt.job = editor.spawnProcess("scoper", ["--project-root", root, ...args, "--json"], root);
    const run = await prompt.job;
    if (active !== prompt || editor.getCwd() !== root) return;
    if (!run.stdout && run.stderr) throw new Error(run.stderr);
    const reply = JSON.parse(run.stdout);
    if (run.exit_code !== 0 || reply.ok !== true || reply.protocol !== 1) {
      throw new Error(reply.error?.message || run.stderr || "Scoper protocol mismatch");
    }
    const values = kind === "scope" ? reply.result.names :
      reply.result.records.map((record: { path: unknown }) => record.path);
    // Fresh opens text paths only. A protocol bytes object is not a filename.
    prompt.choices = values.filter((value: unknown) => typeof value === "string");
    suggest(prompt);
    if (!prompt.choices.length) editor.setStatus(kind === "scope" ? "No saved scopes" : "No eligible files in this scope");
  } catch (err) {
    if (active === prompt && editor.getCwd() === root) editor.setStatus("Scoper: " + String(err));
  } finally {
    prompt.job = undefined;
  }
}

registerHandler("scoper_pick", () => load(editor.getCwd()));
editor.on("prompt_changed", event => {
  if (active && event.prompt_type === active.id) {
    if (editor.getCwd() !== active.root) {
      cancel();
      editor.setPromptSuggestions([]);
    } else {
      active.input = event.input;
      suggest(active);
    }
  }
  return true;
});
editor.on("prompt_cancelled", event => {
  if (event.prompt_type === active?.id) cancel();
  return true;
});
editor.on("prompt_confirmed", event => {
  const prompt = active;
  if (!prompt || event.prompt_type !== prompt.id) return true;
  cancel();
  if (editor.getCwd() !== prompt.root || !prompt.choices.includes(event.input)) return true;
  if (prompt.kind === "scope") load(prompt.root, event.input);
  else editor.openFile(event.input);
  return true;
});
editor.registerCommand("Scoper: Find File", "Open a file in a saved project scope", "scoper_pick");
