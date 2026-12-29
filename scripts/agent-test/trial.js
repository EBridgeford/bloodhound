// Agent trials, as a Code Mode script for opencode: it uses the globals `tools` and `llm`.
// Run it with `execute` after setting the options, for example:
//   globalThis.TRIAL = { repo: "/path/to/checkout", dir: "/tmp/agent-test", bloodhound: "/path/to/bloodhound" }
// and then the text of this file. Finished trials are skipped, so it can be run again after a stop.

const cfg = {
  repo: null,
  dir: "/tmp/agent-test",
  bloodhound: "bloodhound",
  skill: null,
  cases: null,
  arms: ["bloodhound", "perf"],
  reps: 3,
  model: "claude-agent/sonnet#medium",
  maxCommands: 15,
  atOnce: 4,
  ...(globalThis.TRIAL ?? {}),
}
if (!cfg.repo) throw new Error("set TRIAL.repo to the checkout")
const harness = `${cfg.repo}/scripts/agent-test`
const skills = {
  bloodhound: cfg.skill ?? `${cfg.repo}/skill/bloodhound/SKILL.md`,
  perf: `${harness}/PERF.md`,
}

const quote = (s) => "'" + String(s).replaceAll("'", "'\\''") + "'"
const shell = async (command) => {
  const done = await tools.shell({ command, workdir: harness })
  if (done.shellID || done.exitCode !== 0) throw new Error(`${command}: ${done.output.slice(-2000)}`)
  return done
}
// The whole output of a shell call, also when the preview was cut.
const textOf = async (done) =>
  done.truncated && done.fullOutputPath ? await Bun.file(done.fullOutputPath).text() : done.output

const QUESTION =
  "A program was changed. The old build is A and the new build is B. Someone reports that build B is slower " +
  "than build A. Find out whether that is so and, if it is, why: name the cause as precisely as the recordings " +
  "allow (which function or place, and what it does more of or waits for). If B is not slower, say so. You " +
  "cannot see the source code or run the program again. Commands are the only way to look at the recordings. " +
  "Aim for at most 3 commands and little output, but use more if you need them."

// Cases in fixtures/agents-large and agents-waits say what kind of question they ask; "where" has one build and its
// own question.
const caseOf = async (name) => {
  for (const set of ["agents-large", "agents-waits"]) {
    const file = Bun.file(`${cfg.repo}/fixtures/${set}/${name}/case.json`)
    if (await file.exists()) return JSON.parse(await file.text())
  }
  return { question: "compare" }
}
const RULES = QUESTION.slice(QUESTION.indexOf("You cannot see"))

const about = async (name, arm, kind) => {
  if (arm !== "bloodhound") return ""
  const runs = JSON.parse(await Bun.file(`${cfg.dir}/cases/${name}/bloodhound.json`).text())
  const of = (build) => Object.keys(runs).filter((r) => runs[r] === build).join(", ")
  if (kind === "where") return `\n\nThe recordings are saved runs of the one build: ${Object.keys(runs).join(", ")}.`
  return `\n\nThe recordings are saved runs. Build A: ${of("A")}. Build B: ${of("B")}.`
}

const text = { type: "string" }
const answerSchema = (actions) => ({
  type: "object",
  additionalProperties: false,
  required: ["action", "command", "slower", "where", "cause"],
  properties: {
    action: { type: "string", enum: actions },
    command: { ...text, description: "the command line to run, or empty when answering" },
    slower: { type: "boolean", description: "when answering: whether B is slower" },
    where: { ...text, description: "when answering: the function or place, or empty" },
    cause: { ...text, description: "when answering: the cause, or that there is none" },
  },
})

const sandbox = async (name, arm, command) => {
  const env = `AGENT_TEST_DIR=${quote(cfg.dir)} BLOODHOUND_BIN=${quote(cfg.bloodhound)} PYTHONDONTWRITEBYTECODE=1`
  return textOf(await shell(`${env} python3 sandbox.py ${quote(name)} ${arm} ${quote(command)}`))
}

const trial = async (name, arm, rep) => {
  const file = `${cfg.dir}/trials/${name}.${arm}.${rep}.json`
  if (await Bun.file(file).exists()) return "kept"
  const system = await Bun.file(skills[arm]).text()
  const asked = await caseOf(name)
  const question =
    (asked.question === "where" ? `${asked.ask} ${RULES}` : QUESTION) + (await about(name, arm, asked.question))
  const commands = []
  let answer = null
  while (!answer) {
    const last = commands.length >= cfg.maxCommands
    const so = commands.map((c) => `$ ${c.command}\n${c.output}`).join("\n")
    const prompt =
      `${question}\n\nCommands so far (${commands.length} of at most ${cfg.maxCommands}):\n${so || "(none)"}\n\n` +
      (last ? "No more commands can be run. Answer now." : "Give the next command, or answer.")
    const schema = answerSchema(last ? ["answer"] : ["command", "answer"])
    const reply = await llm(prompt, { schema, system, model: cfg.model, label: `${name} ${arm} ${rep}`, retries: 2 })
    if (reply.action === "answer" || last) {
      answer = { slower: reply.slower, where: reply.where, cause: reply.cause }
    } else {
      commands.push({ command: reply.command, output: await sandbox(name, arm, reply.command) })
    }
  }
  const chars = commands.reduce((n, c) => n + c.output.length, 0)
  const saved = { case: name, arm, rep, model: cfg.model, question, commands, chars, answer }
  await Bun.write(file, JSON.stringify(saved, null, 1))
  return "done"
}

const listed = await shell(
  "PYTHONDONTWRITEBYTECODE=1 python3 -c 'import common, json; print(json.dumps(common.names()))'",
)
const names = cfg.cases ?? JSON.parse(listed.output)
await shell(`mkdir -p ${quote(cfg.dir + "/trials")}`)

const queue = []
for (let rep = 1; rep <= cfg.reps; rep++)
  for (const name of names) for (const arm of cfg.arms) queue.push([name, arm, rep])

const result = { done: 0, kept: 0, failed: [] }
const worker = async () => {
  for (let next = queue.shift(); next; next = queue.shift()) {
    try {
      result[await trial(...next)]++
    } catch (error) {
      result.failed.push(`${next.join(" ")}: ${String(error.message ?? error).slice(0, 300)}`)
    }
  }
}
await Promise.all(Array.from({ length: cfg.atOnce }, worker))
return result
