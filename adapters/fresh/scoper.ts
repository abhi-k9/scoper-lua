// Fresh 0.5.9. Both prompts are read-only views of one workspace.
const editor = getEditor();
const scopePrompt = "scoper-read-scope";
const filePrompt = "scoper-read-file";
let generation = 0;
let pending: ReturnType<typeof editor.spawnProcess> | null = null;
let root = "";
let choices: { id: string; text: string; value: string }[] = [];

function cancel() {
  generation++;
  if (pending) pending.kill();
  pending = null;
}

function suggest(input: string) {
  const query = input.toLowerCase();
  editor.setPromptSuggestions(choices.filter(x => x.text.toLowerCase().includes(query)).slice(0, 200));
}

async function load(prompt: string, args: string[], title: string) {
  cancel();
  const current = generation;
  choices = [];
  editor.startPrompt(title, prompt);
  editor.setPromptSuggestions([]);
  try {
    pending = editor.spawnProcess("scoper", ["--project-root", root, ...args, "--json"], root);
    const run = await pending;
    if (generation !== current || editor.getCwd() !== root) return;
    const reply = JSON.parse(run.stdout);
    if (run.exit_code !== 0 || !reply.ok || reply.protocol !== 1) {
      throw new Error(reply.error?.message || run.stderr || "Scoper protocol mismatch");
    }
    const values: string[] = prompt === scopePrompt ? reply.result.names :
      reply.result.records.map((record: {path: unknown}) => record.path).filter((path: unknown) => typeof path === "string");
    choices = values.map(value => ({ id: value, text: value, value }));
    suggest(queryText);
    if (!choices.length) editor.setStatus("No eligible files in this scope");
  } catch (err) {
    if (generation === current) editor.setStatus("Scoper: " + String(err));
  } finally {
    if (generation === current) pending = null;
  }
}
let queryText = "";
registerHandler("scoper_pick", () => {
  root = editor.getCwd();
  queryText = "";
  return load(scopePrompt, ["scope", "list"], "Choose a Scoper scope");
});
editor.on("prompt_changed", event => {
  if (event.prompt_type === scopePrompt || event.prompt_type === filePrompt) {
    queryText = event.input;
    suggest(queryText);
  }
  return true;
});
editor.on("prompt_cancelled", event => {
  if (event.prompt_type === scopePrompt || event.prompt_type === filePrompt) cancel();
  return true;
});
editor.on("prompt_confirmed", event => {
  if (event.prompt_type !== scopePrompt && event.prompt_type !== filePrompt) return true;
  if (editor.getCwd() !== root || !choices.some(x => x.value === event.input)) return true;
  if (event.prompt_type === scopePrompt) {
    queryText = "";
    load(filePrompt, ["files", "--scope", event.input], "Open a scoped file");
  } else {
    cancel();
    editor.openFile(event.input);
  }
  return true;
});
editor.registerCommand("Scoper: Find File", "Open a file in a saved project scope", "scoper_pick");
